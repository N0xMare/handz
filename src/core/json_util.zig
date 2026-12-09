const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = std.json.Value;
pub const ObjectMap = std.json.ObjectMap;
pub const Array = std.json.Array;

/// Hard bound on JSON container nesting depth across all recursive core walkers.
pub const MAX_JSON_DEPTH: u16 = 64;

comptime {
    std.debug.assert(MAX_JSON_DEPTH >= 16 and MAX_JSON_DEPTH <= 256);
}

pub fn parse(allocator: Allocator, input: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, allocator, input, .{
        .allocate = .alloc_always,
    });
}

pub fn parseLeaky(allocator: Allocator, input: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, allocator, input, .{
        .allocate = .alloc_always,
    });
}

pub fn exceedsMaxDepth(val: Value, max_depth: u16) bool {
    return exceedsMaxDepthRec(val, max_depth, 0);
}

fn exceedsMaxDepthRec(val: Value, max_depth: u16, depth: u16) bool {
    if (depth >= max_depth) {
        return val == .array or val == .object;
    }
    return switch (val) {
        .array => |arr| blk: {
            for (arr.items) |item| {
                if (exceedsMaxDepthRec(item, max_depth, depth + 1)) break :blk true;
            }
            break :blk false;
        },
        .object => |obj| blk: {
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (exceedsMaxDepthRec(entry.value_ptr.*, max_depth, depth + 1)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// Formats `val` with fixed decimal places using exact integer arithmetic (zero `std.fmt.float` / Dragonbox).
/// Handles negative numbers, normalizes `-0.0` -> `0.0`, formats NaN/Inf safely, and rounds half-away-from-zero.
pub fn formatFixed(buf: []u8, val: f64, comptime decimals: u8) []const u8 {
    comptime {
        std.debug.assert(decimals <= 9);
    }
    std.debug.assert(buf.len >= 32);
    if (!std.math.isFinite(val)) {
        if (std.math.isNan(val)) return copyTrunc(buf, "nan");
        return copyTrunc(buf, if (val < 0.0) "-inf" else "inf");
    }

    const is_neg = val < 0.0;
    const abs_v = @abs(val);

    if (decimals == 0) {
        const rounded = @round(abs_v);
        if (rounded >= 9.0e18) return formatCompactFloat(buf, val);
        const iv: u64 = @intFromFloat(rounded);
        var w: std.Io.Writer = .fixed(buf);
        if (is_neg and iv > 0) w.writeByte('-') catch unreachable;
        w.print("{d}", .{iv}) catch unreachable;
        return w.buffered();
    }

    if (abs_v >= 1.0e15) return formatCompactFloat(buf, val);

    const scale_u64: u64 = comptime pow10U64(decimals);
    const scale_f: f64 = @floatFromInt(scale_u64);
    var int_part: u64 = undefined;
    var frac_part: u64 = undefined;
    if (abs_v * scale_f < 9.0e15) {
        const scaled: u64 = @intFromFloat(@round(abs_v * scale_f));
        int_part = scaled / scale_u64;
        frac_part = scaled % scale_u64;
    } else {
        int_part = @intFromFloat(@floor(abs_v));
        const frac_f = abs_v - @as(f64, @floatFromInt(int_part));
        frac_part = @intFromFloat(@round(frac_f * scale_f));
        if (frac_part >= scale_u64) {
            frac_part -= scale_u64;
            int_part += 1;
        }
    }

    var w: std.Io.Writer = .fixed(buf);
    if (is_neg and (int_part > 0 or frac_part > 0)) {
        w.writeByte('-') catch unreachable;
    }
    w.print("{d}.", .{int_part}) catch unreachable;
    var frac_digits: [decimals]u8 = undefined;
    var rem = frac_part;
    var idx: usize = decimals;
    while (idx > 0) {
        idx -= 1;
        frac_digits[idx] = '0' + @as(u8, @intCast(rem % 10));
        rem /= 10;
    }
    w.writeAll(&frac_digits) catch unreachable;
    return w.buffered();
}

pub fn formatCompactFloat(buf: []u8, val: f64) []const u8 {
    std.debug.assert(buf.len >= 32);
    var w: std.Io.Writer = .fixed(buf);
    writeCompactFloat(&w, val) catch unreachable;
    return w.buffered();
}

/// Writes a compact JSON-compatible float with up to 15 significant digits using pure integer/power-of-10
/// scaling (zero `std.fmt.float` / Dragonbox). Preserves high-precision unknown vendor fields (`logprob`,
/// `score`, timestamps, pricing), emits `null` for non-finite values, exact integers without `.0`, decimal
/// notation for `[1e-6, 1e15)`, and scientific notation outside that range.
pub fn writeCompactFloat(writer: *std.Io.Writer, val: f64) std.Io.Writer.Error!void {
    if (!std.math.isFinite(val)) {
        try writer.writeAll("null");
        return;
    }
    if (val == 0.0) {
        try writer.writeByte('0');
        return;
    }

    var abs_v = val;
    if (abs_v < 0.0) {
        try writer.writeByte('-');
        abs_v = -abs_v;
    }

    if (abs_v >= 1.0 and abs_v < 1.0e15 and @floor(abs_v) == abs_v) {
        const iv: u64 = @intFromFloat(abs_v);
        try writer.print("{d}", .{iv});
        return;
    }

    var mant = abs_v;
    var exp: i32 = 0;

    if (mant >= 1.0) {
        const pos_pows = [_]struct { f: f64, e: i32 }{
            .{ .f = 1.0e256, .e = 256 },
            .{ .f = 1.0e128, .e = 128 },
            .{ .f = 1.0e64, .e = 64 },
            .{ .f = 1.0e32, .e = 32 },
            .{ .f = 1.0e16, .e = 16 },
            .{ .f = 1.0e8, .e = 8 },
            .{ .f = 1.0e4, .e = 4 },
            .{ .f = 1.0e2, .e = 2 },
            .{ .f = 1.0e1, .e = 1 },
        };
        for (pos_pows) |p| {
            if (mant >= p.f) {
                mant /= p.f;
                exp += p.e;
            }
        }
    } else {
        const neg_pows = [_]struct { thresh: f64, mul: f64, e: i32 }{
            .{ .thresh = 1.0e-255, .mul = 1.0e256, .e = 256 },
            .{ .thresh = 1.0e-127, .mul = 1.0e128, .e = 128 },
            .{ .thresh = 1.0e-63, .mul = 1.0e64, .e = 64 },
            .{ .thresh = 1.0e-31, .mul = 1.0e32, .e = 32 },
            .{ .thresh = 1.0e-15, .mul = 1.0e16, .e = 16 },
            .{ .thresh = 1.0e-7, .mul = 1.0e8, .e = 8 },
            .{ .thresh = 1.0e-3, .mul = 1.0e4, .e = 4 },
            .{ .thresh = 1.0e-1, .mul = 1.0e2, .e = 2 },
            .{ .thresh = 1.0, .mul = 1.0e1, .e = 1 },
        };
        for (neg_pows) |p| {
            if (mant < p.thresh) {
                mant *= p.mul;
                exp -= p.e;
            }
        }
    }

    var guard: u8 = 0;
    while (mant >= 10.0 and guard < 16) : (guard += 1) {
        mant /= 10.0;
        exp += 1;
    }
    guard = 0;
    while (mant < 1.0 and exp > -330 and guard < 16) : (guard += 1) {
        mant *= 10.0;
        exp -= 1;
    }

    // 15 significant digits fits cleanly inside both u64 and IEEE-754 f64 exact integer range (<= 9.007e15).
    const scale14: u64 = 100_000_000_000_000;
    const limit15: u64 = 1_000_000_000_000_000;
    var scaled: u64 = @intFromFloat(@round(mant * @as(f64, @floatFromInt(scale14))));
    if (scaled >= limit15) {
        scaled /= 10;
        exp += 1;
    }
    if (scaled == 0) {
        try writer.writeByte('0');
        return;
    }

    var digits: [15]u8 = undefined;
    var rem = scaled;
    var idx: usize = 15;
    while (idx > 0) {
        idx -= 1;
        digits[idx] = '0' + @as(u8, @intCast(rem % 10));
        rem /= 10;
    }
    var sig_len: usize = 15;
    while (sig_len > 1 and digits[sig_len - 1] == '0') : (sig_len -= 1) {}

    if (exp >= -6 and exp < 15) {
        if (exp >= 0) {
            const int_digits: usize = @intCast(exp + 1);
            if (sig_len <= int_digits) {
                try writer.writeAll(digits[0..sig_len]);
                for (0..(int_digits - sig_len)) |_| try writer.writeByte('0');
            } else {
                try writer.writeAll(digits[0..int_digits]);
                try writer.writeByte('.');
                try writer.writeAll(digits[int_digits..sig_len]);
            }
        } else {
            const leading_zeros: usize = @intCast(-exp - 1);
            try writer.writeAll("0.");
            for (0..leading_zeros) |_| try writer.writeByte('0');
            try writer.writeAll(digits[0..sig_len]);
        }
        return;
    }

    try writer.writeByte(digits[0]);
    if (sig_len > 1) {
        try writer.writeByte('.');
        try writer.writeAll(digits[1..sig_len]);
    }
    try writer.writeByte('e');
    if (exp >= 0) {
        try writer.print("+{d}", .{exp});
    } else {
        try writer.print("-{d}", .{@abs(exp)});
    }
}

fn pow10U64(comptime exp: u8) u64 {
    var acc: u64 = 1;
    inline for (0..exp) |_| acc *= 10;
    return acc;
}

fn copyTrunc(buf: []u8, src: []const u8) []const u8 {
    const n = @min(buf.len, src.len);
    @memcpy(buf[0..n], src[0..n]);
    return buf[0..n];
}

pub fn writeJsonString(writer: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c >= 0x20 and c != '"' and c != '\\') continue;
        if (i > start) try writer.writeAll(s[start..i]);
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            0x08 => try writer.writeAll("\\b"),
            0x0c => try writer.writeAll("\\f"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                const hex = "0123456789abcdef";
                var esc = [6]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] };
                try writer.writeAll(&esc);
            },
        }
        start = i + 1;
    }
    if (start < s.len) try writer.writeAll(s[start..]);
    try writer.writeByte('"');
}

fn writeIndent(writer: *std.Io.Writer, spaces: u16) std.Io.Writer.Error!void {
    const chunk = "                ";
    var rem: usize = spaces;
    while (rem > 0) {
        const take = @min(rem, chunk.len);
        try writer.writeAll(chunk[0..take]);
        rem -= take;
    }
}

/// Writes a `Value` as minified or indented JSON with depth strictly bounded by `MAX_JSON_DEPTH`.
pub fn writeJsonValue(
    writer: *std.Io.Writer,
    val: Value,
    pretty: bool,
    indent: u16,
    depth: u16,
) std.Io.Writer.Error!void {
    if (depth >= MAX_JSON_DEPTH and (val == .array or val == .object)) {
        try writer.writeAll("null");
        return;
    }
    switch (val) {
        .null => try writer.writeAll("null"),
        .bool => |b| try writer.writeAll(if (b) "true" else "false"),
        .integer => |i| try writer.print("{d}", .{i}),
        .float => |f| try writeCompactFloat(writer, f),
        .number_string => |s| try writer.writeAll(s),
        .string => |s| try writeJsonString(writer, s),
        .array => |arr| {
            if (arr.items.len == 0) {
                try writer.writeAll("[]");
                return;
            }
            try writer.writeByte('[');
            for (arr.items, 0..) |item, idx| {
                if (idx > 0) try writer.writeByte(',');
                if (pretty) {
                    try writer.writeByte('\n');
                    try writeIndent(writer, indent + 1);
                }
                try writeJsonValue(writer, item, pretty, indent + 1, depth + 1);
            }
            if (pretty) {
                try writer.writeByte('\n');
                try writeIndent(writer, indent);
            }
            try writer.writeByte(']');
        },
        .object => |obj| {
            if (obj.count() == 0) {
                try writer.writeAll("{}");
                return;
            }
            try writer.writeByte('{');
            var it = obj.iterator();
            var idx: usize = 0;
            while (it.next()) |entry| : (idx += 1) {
                if (idx > 0) try writer.writeByte(',');
                if (pretty) {
                    try writer.writeByte('\n');
                    try writeIndent(writer, indent + 1);
                }
                try writeJsonString(writer, entry.key_ptr.*);
                try writer.writeAll(if (pretty) ": " else ":");
                try writeJsonValue(writer, entry.value_ptr.*, pretty, indent + 1, depth + 1);
            }
            if (pretty) {
                try writer.writeByte('\n');
                try writeIndent(writer, indent);
            }
            try writer.writeByte('}');
        },
    }
}

/// Wrapper for pre-encoded valid JSON bytes spliced verbatim by `writeAny`.
pub const Raw = struct {
    bytes: []const u8,
};

/// Direct zero-DOM JSON serializer for structs, slices, tuples, strings, ints, floats,
/// bools, enums (`@tagName`), `Raw`, and `Value`.
///
/// Struct convention: optional fields (`?T`) whose value is `null` are omitted; explicit
/// `.null` values (and `null` elements inside slices/tuples or top-level optionals) emit `null`.
pub fn writeAny(w: *std.Io.Writer, val: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(val);
    if (T == Raw) return w.writeAll(val.bytes);
    if (T == Value) return writeJsonValue(w, val, false, 0, 0);
    switch (@typeInfo(T)) {
        .null => try w.writeAll("null"),
        .bool => try w.writeAll(if (val) "true" else "false"),
        .int, .comptime_int => try w.print("{d}", .{val}),
        .comptime_float => try writeCompactFloat(w, @as(f64, val)),
        .float => try writeCompactFloat(w, if (T == f64) val else @floatCast(val)),
        .@"enum", .enum_literal => try writeJsonString(w, @tagName(val)),
        .optional => if (val) |v| try writeAny(w, v) else try w.writeAll("null"),
        .array => |a| if (a.child == u8) try writeJsonString(w, &val) else {
            try w.writeByte('[');
            for (val, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeAny(w, item);
            }
            try w.writeByte(']');
        },
        .pointer => |p| switch (p.size) {
            .one => switch (@typeInfo(p.child)) {
                .array => |a| if (a.child == u8) try writeJsonString(w, val) else try writeAny(w, val.*),
                else => try writeAny(w, val.*),
            },
            .slice => if (p.child == u8) try writeJsonString(w, val) else {
                try w.writeByte('[');
                for (val, 0..) |item, i| {
                    if (i > 0) try w.writeByte(',');
                    try writeAny(w, item);
                }
                try w.writeByte(']');
            },
            else => @compileError("writeAny unsupported pointer type: " ++ @typeName(T)),
        },
        .@"struct" => |st| if (st.is_tuple) {
            try w.writeByte('[');
            inline for (st.field_names, 0..) |fname, i| {
                if (i > 0) try w.writeByte(',');
                try writeAny(w, @field(val, fname));
            }
            try w.writeByte(']');
        } else {
            try w.writeByte('{');
            var first = true;
            inline for (st.field_names, st.field_types) |fname, FType| {
                const fv = @field(val, fname);
                if (@typeInfo(FType) == .optional) {
                    if (fv) |unwrapped| {
                        if (!first) try w.writeByte(',');
                        first = false;
                        try writeJsonString(w, fname);
                        try w.writeByte(':');
                        try writeAny(w, unwrapped);
                    }
                } else {
                    if (!first) try w.writeByte(',');
                    first = false;
                    try writeJsonString(w, fname);
                    try w.writeByte(':');
                    try writeAny(w, fv);
                }
            }
            try w.writeByte('}');
        },
        else => @compileError("writeAny unsupported type: " ++ @typeName(T)),
    }
}

pub fn stringifyAny(allocator: Allocator, val: anytype) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    writeAny(&out.writer, val) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn stringifyValue(allocator: Allocator, val: Value, pretty: bool) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    writeJsonValue(&out.writer, val, pretty, 0, 0) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

pub fn stringify(allocator: Allocator, val: anytype) ![]u8 {
    if (@TypeOf(val) == Value) {
        return stringifyValue(allocator, val, false);
    }
    return std.json.Stringify.valueAlloc(allocator, val, .{ .whitespace = .minified });
}

pub fn stringifyPretty(allocator: Allocator, val: anytype) ![]u8 {
    if (@TypeOf(val) == Value) {
        return stringifyValue(allocator, val, true);
    }
    return std.json.Stringify.valueAlloc(allocator, val, .{ .whitespace = .indent_1 });
}

/// Writes `val` as indented JSON starting at the given `indent` and `depth` levels.
/// Used by `Transcript`'s per-item serialization cache to match `stringifyPretty` byte-for-byte.
pub fn stringifyPrettyAt(allocator: Allocator, val: Value, indent: u16, depth: u16) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    writeJsonValue(&out.writer, val, true, indent, depth) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

/// Serializes `obj` as minified JSON while omitting a single top-level key (`exclude_key`),
/// avoiding any intermediate `ObjectMap` or child `Value` clone.
pub fn stringifyObjectExcludingKey(
    allocator: Allocator,
    obj: ObjectMap,
    exclude_key: []const u8,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    writeObjectExcludingKey(&out.writer, obj, exclude_key) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeObjectExcludingKey(
    writer: *std.Io.Writer,
    obj: ObjectMap,
    exclude_key: []const u8,
) std.Io.Writer.Error!void {
    try writer.writeByte('{');
    var it = obj.iterator();
    var idx: usize = 0;
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, exclude_key)) continue;
        if (idx > 0) try writer.writeByte(',');
        try writeJsonString(writer, entry.key_ptr.*);
        try writer.writeByte(':');
        try writeJsonValue(writer, entry.value_ptr.*, false, 0, 1);
        idx += 1;
    }
    try writer.writeByte('}');
}

pub fn writeObjectWithRawArray(
    writer: *std.Io.Writer,
    obj: ObjectMap,
    raw_key: []const u8,
    raw_items: []const []const u8,
) std.Io.Writer.Error!void {
    return writeObjectWithRawArrayAndField(writer, obj, raw_key, raw_items, null, null);
}

/// Writes a minified JSON object preserving exact key order, substituting `raw_array_key`
/// with `[raw_items...]` and optionally substituting `raw_field_key` with `raw_field_json`.
pub fn writeObjectWithRawArrayAndField(
    writer: *std.Io.Writer,
    obj: ObjectMap,
    raw_array_key: ?[]const u8,
    raw_items: []const []const u8,
    raw_field_key: ?[]const u8,
    raw_field_json: ?[]const u8,
) std.Io.Writer.Error!void {
    try writer.writeByte('{');
    var it = obj.iterator();
    var idx: usize = 0;
    while (it.next()) |entry| : (idx += 1) {
        if (idx > 0) try writer.writeByte(',');
        try writeJsonString(writer, entry.key_ptr.*);
        try writer.writeByte(':');
        if (raw_array_key != null and std.mem.eql(u8, entry.key_ptr.*, raw_array_key.?)) {
            try writer.writeByte('[');
            for (raw_items, 0..) |item_json, i| {
                if (i > 0) try writer.writeByte(',');
                try writer.writeAll(item_json);
            }
            try writer.writeByte(']');
        } else if (raw_field_key != null and raw_field_json != null and std.mem.eql(u8, entry.key_ptr.*, raw_field_key.?)) {
            try writer.writeAll(raw_field_json.?);
        } else {
            try writeJsonValue(writer, entry.value_ptr.*, false, 0, 1);
        }
    }
    try writer.writeByte('}');
}

pub fn stringifyObjectWithRawArray(
    allocator: Allocator,
    obj: ObjectMap,
    raw_key: []const u8,
    raw_items: []const []const u8,
) Allocator.Error![]u8 {
    return stringifyObjectWithRawArrayAndField(allocator, obj, raw_key, raw_items, null, null);
}

pub fn stringifyObjectWithRawArrayAndField(
    allocator: Allocator,
    obj: ObjectMap,
    raw_array_key: ?[]const u8,
    raw_items: []const []const u8,
    raw_field_key: ?[]const u8,
    raw_field_json: ?[]const u8,
) Allocator.Error![]u8 {
    var est: usize = 512;
    if (raw_array_key != null) {
        for (raw_items) |s| est += s.len + 1;
    }
    if (raw_field_json) |rf| est += rf.len;
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, est);
    errdefer out.deinit();
    writeObjectWithRawArrayAndField(&out.writer, obj, raw_array_key, raw_items, raw_field_key, raw_field_json) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

pub fn stringifyObjectWithRawField(
    allocator: Allocator,
    obj: ObjectMap,
    raw_field_key: []const u8,
    raw_field_json: []const u8,
) Allocator.Error![]u8 {
    return stringifyObjectWithRawArrayAndField(allocator, obj, null, &.{}, raw_field_key, raw_field_json);
}

/// Stack buffer size for zero-alloc `std.json.Scanner` BitStack (`init_capacity` is `cache_line`,
/// so `growCapacity(1)` requests `cache_line + 1` bytes on the first `{`).
pub const SCANNER_STACK_BYTES: usize = @max(256, std.atomic.cache_line * 2);

/// Reads an unescaped JSON string token directly from the scanner's input slice without allocation.
/// Returns `null` if the next token is escaped, not a string, or malformed.
pub fn scanSimpleKey(scanner: *std.json.Scanner) ?[]const u8 {
    const tok = scanner.next() catch return null;
    return switch (tok) {
        .string => |s| s,
        else => null,
    };
}

/// Reads a JSON string token (including escape sequences like `\n`, `\"`, `\uXXXX`) into `buf`
/// without heap allocation. Returns a zero-copy slice into the input when unescaped, a slice into
/// `buf` when escaped and fitting within `buf`, or `null` on non-string, syntax error, or overflow.
pub fn scanStringInto(scanner: *std.json.Scanner, buf: []u8) ?[]const u8 {
    const first = scanner.next() catch return null;
    switch (first) {
        .string => |s| return s,
        .partial_string,
        .partial_string_escaped_1,
        .partial_string_escaped_2,
        .partial_string_escaped_3,
        .partial_string_escaped_4,
        => {
            var len: usize = 0;
            var tok = first;
            var pieces: usize = 0;
            const max_pieces: usize = buf.len *| 2 +| 4;
            while (pieces < max_pieces) : (pieces += 1) {
                const piece: []const u8 = switch (tok) {
                    .string => |s| s,
                    .partial_string => |s| s,
                    .partial_string_escaped_1 => |*a| a[0..],
                    .partial_string_escaped_2 => |*a| a[0..],
                    .partial_string_escaped_3 => |*a| a[0..],
                    .partial_string_escaped_4 => |*a| a[0..],
                    else => return null,
                };
                if (len + piece.len > buf.len) return null;
                @memcpy(buf[len .. len + piece.len], piece);
                len += piece.len;
                if (tok == .string) return buf[0..len];
                tok = scanner.next() catch return null;
            }
            return null;
        },
        else => return null,
    }
}

pub fn scanInt(scanner: *std.json.Scanner) ?i64 {
    const tok = scanner.next() catch return null;
    return switch (tok) {
        .number => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// Deterministic canonical JSON with sorted object keys (for compaction fingerprints & edit comparison).
pub fn stringifySorted(allocator: Allocator, val: Value) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    writeSortedValue(allocator, &out.writer, val, 0) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeSortedValue(allocator: Allocator, writer: *std.Io.Writer, val: Value, depth: u16) !void {
    if (depth >= MAX_JSON_DEPTH and (val == .array or val == .object)) {
        try writer.writeAll("null");
        return;
    }
    switch (val) {
        .null => try writer.writeAll("null"),
        .bool => |b| try writer.writeAll(if (b) "true" else "false"),
        .integer => |i| try writer.print("{d}", .{i}),
        .float => |f| try writeCompactFloat(writer, f),
        .number_string => |s| try writer.writeAll(s),
        .string => |s| try writeJsonString(writer, s),
        .array => |arr| {
            try writer.writeByte('[');
            for (arr.items, 0..) |item, idx| {
                if (idx > 0) try writer.writeByte(',');
                try writeSortedValue(allocator, writer, item, depth + 1);
            }
            try writer.writeByte(']');
        },
        .object => |obj| {
            const count = obj.count();
            const keys = try allocator.alloc([]const u8, count);
            defer allocator.free(keys);
            var it = obj.iterator();
            var idx: usize = 0;
            while (it.next()) |entry| : (idx += 1) {
                keys[idx] = entry.key_ptr.*;
            }
            std.sort.heap([]const u8, keys, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lessThan);
            try writer.writeByte('{');
            for (keys, 0..) |k, i| {
                if (i > 0) try writer.writeByte(',');
                try writeJsonString(writer, k);
                try writer.writeByte(':');
                try writeSortedValue(allocator, writer, obj.get(k).?, depth + 1);
            }
            try writer.writeByte('}');
        },
    }
}

pub fn clone(allocator: Allocator, val: Value) Allocator.Error!Value {
    return cloneDepth(allocator, val, 0);
}

fn cloneDepth(allocator: Allocator, val: Value, depth: u16) Allocator.Error!Value {
    if (depth >= MAX_JSON_DEPTH and (val == .array or val == .object)) return .null;
    return switch (val) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .number_string => |s| .{ .number_string = try allocator.dupe(u8, s) },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |arr| blk: {
            var out = Array.init(allocator);
            errdefer out.deinit();
            try out.ensureTotalCapacity(arr.items.len);
            for (arr.items) |item| {
                try out.append(try cloneDepth(allocator, item, depth + 1));
            }
            break :blk .{ .array = out };
        },
        .object => |obj| blk: {
            var out: ObjectMap = .empty;
            errdefer out.deinit(allocator);
            try out.ensureTotalCapacity(allocator, obj.count());
            var it = obj.iterator();
            while (it.next()) |entry| {
                const k = try allocator.dupe(u8, entry.key_ptr.*);
                const v = try cloneDepth(allocator, entry.value_ptr.*, depth + 1);
                try out.put(allocator, k, v);
            }
            break :blk .{ .object = out };
        },
    };
}

pub fn newObject() Value {
    return .{ .object = .empty };
}

pub fn newArray(allocator: Allocator) Value {
    return .{ .array = Array.init(allocator) };
}

pub fn putString(allocator: Allocator, obj: *ObjectMap, key: []const u8, val: []const u8) !void {
    try obj.put(allocator, try allocator.dupe(u8, key), .{ .string = try allocator.dupe(u8, val) });
}

pub fn putInt(allocator: Allocator, obj: *ObjectMap, key: []const u8, val: i64) !void {
    try obj.put(allocator, try allocator.dupe(u8, key), .{ .integer = val });
}

pub fn putFloat(allocator: Allocator, obj: *ObjectMap, key: []const u8, val: f64) !void {
    try obj.put(allocator, try allocator.dupe(u8, key), .{ .float = val });
}

pub fn putBool(allocator: Allocator, obj: *ObjectMap, key: []const u8, val: bool) !void {
    try obj.put(allocator, try allocator.dupe(u8, key), .{ .bool = val });
}

pub fn putValue(allocator: Allocator, obj: *ObjectMap, key: []const u8, val: Value) !void {
    try obj.put(allocator, try allocator.dupe(u8, key), val);
}

pub fn getString(val: Value, key: []const u8) ?[]const u8 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn getInt(val: Value, key: []const u8) ?i64 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    const min_i64: f64 = -9223372036854775808.0; // -2^63 (exact in f64)
    const max_i64_excl: f64 = 9223372036854775808.0; // +2^63 (exact in f64)
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (std.math.isFinite(f) and f >= min_i64 and f < max_i64_excl) @intFromFloat(f) else null,
        else => null,
    };
}

pub fn getFloat(val: Value, key: []const u8) ?f64 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

pub fn getBool(val: Value, key: []const u8) ?bool {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

pub fn getObject(val: Value, key: []const u8) ?ObjectMap {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

pub fn getArray(val: Value, key: []const u8) ?[]const Value {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .array) v.array.items else null;
}

pub fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (prefix.len > haystack.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

pub fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (suffix.len > haystack.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

pub fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    const first_lo = std.ascii.toLower(needle[0]);
    const first_hi = std.ascii.toUpper(needle[0]);
    const limit = haystack.len - needle.len;
    var i: usize = 0;
    while (i <= limit) : (i += 1) {
        const c = haystack[i];
        if ((c == first_lo or c == first_hi) and std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) {
            return i;
        }
    }
    return null;
}

pub fn sha256Bytes(data: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return digest;
}

pub fn hexFromDigest(digest: [32]u8) [64]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn digestFromHex(hex: []const u8) ?[32]u8 {
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return null;
    return out;
}

pub fn sha256Hex(data: []const u8) [64]u8 {
    return hexFromDigest(sha256Bytes(data));
}

pub fn sha256HexAlloc(allocator: Allocator, data: []const u8) ![]u8 {
    const hex = sha256Hex(data);
    return allocator.dupe(u8, &hex);
}

/// Extract concatenated text from a string content or list of content parts (`text`, `input_text`, `output_text`).
pub fn extractPlainText(allocator: Allocator, content: Value) ![]u8 {
    switch (content) {
        .string => |s| return allocator.dupe(u8, s),
        .array => |arr| {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            for (arr.items) |part| {
                if (part != .object) continue;
                const t = getString(part, "type") orelse continue;
                if (std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "output_text")) {
                    if (getString(part, "text")) |txt| {
                        try out.appendSlice(allocator, txt);
                    }
                }
            }
            return out.toOwnedSlice(allocator);
        },
        else => return allocator.dupe(u8, ""),
    }
}

/// Format a 32-hex-char session ID as a standard 36-char hyphenated UUID (`xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`).
pub fn formatUuid36(hex32: []const u8) [36]u8 {
    var out: [36]u8 = undefined;
    if (hex32.len >= 36 and hex32[8] == '-' and hex32[13] == '-' and hex32[18] == '-' and hex32[23] == '-') {
        @memcpy(&out, hex32[0..36]);
        return out;
    }
    var clean: [32]u8 = @splat('0');
    var j: usize = 0;
    for (hex32) |c| {
        if (c == '-') continue;
        if (j >= 32) break;
        clean[j] = std.ascii.toLower(c);
        j += 1;
    }
    @memcpy(out[0..8], clean[0..8]);
    out[8] = '-';
    @memcpy(out[9..13], clean[8..12]);
    out[13] = '-';
    @memcpy(out[14..18], clean[12..16]);
    out[18] = '-';
    @memcpy(out[19..23], clean[16..20]);
    out[23] = '-';
    @memcpy(out[24..36], clean[20..32]);
    return out;
}

test "json_util preserves key order and sorted stringify is deterministic" {
    const gpa = std.testing.allocator;
    var parsed = try parse(gpa, "{\"z\":1,\"a\":2,\"m\":{\"b\":true,\"a\":null}}");
    defer parsed.deinit();

    const exact = try stringify(gpa, parsed.value);
    defer gpa.free(exact);
    try std.testing.expectEqualStrings("{\"z\":1,\"a\":2,\"m\":{\"b\":true,\"a\":null}}", exact);

    const sorted = try stringifySorted(gpa, parsed.value);
    defer gpa.free(sorted);
    try std.testing.expectEqualStrings("{\"a\":2,\"m\":{\"a\":null,\"b\":true},\"z\":1}", sorted);

    const uuid = formatUuid36("00000000000040008000000000000001");
    try std.testing.expectEqualStrings("00000000-0000-4000-8000-000000000001", &uuid);
}

test "formatFixed and writeCompactFloat edge cases without std.fmt.float" {
    var buf: [64]u8 = undefined;

    try std.testing.expectEqualStrings("0", formatFixed(&buf, 0.0, 0));
    try std.testing.expectEqualStrings("0", formatFixed(&buf, -0.0, 0));
    try std.testing.expectEqualStrings("0.0", formatFixed(&buf, -0.0, 1));
    try std.testing.expectEqualStrings("0.00", formatFixed(&buf, -0.0, 2));
    try std.testing.expectEqualStrings("0.0", formatFixed(&buf, -0.001, 1));
    try std.testing.expectEqualStrings("-0.1", formatFixed(&buf, -0.06, 1));
    try std.testing.expectEqualStrings("0", formatFixed(&buf, -0.4, 0));
    try std.testing.expectEqualStrings("-1", formatFixed(&buf, -0.6, 0));
    try std.testing.expectEqualStrings("1", formatFixed(&buf, 0.5, 0));
    try std.testing.expectEqualStrings("3", formatFixed(&buf, 2.5, 0));
    try std.testing.expectEqualStrings("1.3", formatFixed(&buf, 1.25, 1));
    try std.testing.expectEqualStrings("0.01", formatFixed(&buf, 0.005, 2));
    try std.testing.expectEqualStrings("1.00", formatFixed(&buf, 0.999, 2));
    try std.testing.expectEqualStrings("10.0", formatFixed(&buf, 9.95, 1));
    try std.testing.expectEqualStrings("-12.34", formatFixed(&buf, -12.34, 2));
    try std.testing.expectEqualStrings("1000000000.123", formatFixed(&buf, 1_000_000_000.123, 3));
    try std.testing.expectEqualStrings("nan", formatFixed(&buf, std.math.nan(f64), 2));
    try std.testing.expectEqualStrings("inf", formatFixed(&buf, std.math.inf(f64), 2));
    try std.testing.expectEqualStrings("-inf", formatFixed(&buf, -std.math.inf(f64), 2));
    try std.testing.expectEqualStrings("1e+20", formatFixed(&buf, 1.0e20, 2));

    var min_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("-999999999999999.125000000", formatFixed(&min_buf, -999_999_999_999_999.125, 9));
    try std.testing.expectEqualStrings("-1234.123456789", formatFixed(&min_buf, -1234.123456789, 9));
    try std.testing.expectEqualStrings("-1.23456789012346e-300", formatCompactFloat(&min_buf, -1.234567890123456e-300));

    try std.testing.expectEqualStrings("null", formatCompactFloat(&buf, std.math.nan(f64)));
    try std.testing.expectEqualStrings("null", formatCompactFloat(&buf, std.math.inf(f64)));
    try std.testing.expectEqualStrings("null", formatCompactFloat(&buf, -std.math.inf(f64)));
    try std.testing.expectEqualStrings("0", formatCompactFloat(&buf, 0.0));
    try std.testing.expectEqualStrings("0", formatCompactFloat(&buf, -0.0));
    try std.testing.expectEqualStrings("42", formatCompactFloat(&buf, 42.0));
    try std.testing.expectEqualStrings("-7", formatCompactFloat(&buf, -7.0));
    try std.testing.expectEqualStrings("1700000000", formatCompactFloat(&buf, 1_700_000_000.0));
    try std.testing.expectEqualStrings("1700000000.123", formatCompactFloat(&buf, 1_700_000_000.123));
    try std.testing.expectEqualStrings("1.5", formatCompactFloat(&buf, 1.500));
    try std.testing.expectEqualStrings("0.00162", formatCompactFloat(&buf, 0.00162));
    try std.testing.expectEqualStrings("0.000001", formatCompactFloat(&buf, 1.0e-6));
    try std.testing.expectEqualStrings("0.0000014", formatCompactFloat(&buf, 1.4e-6));
    try std.testing.expectEqualStrings("0.9999999", formatCompactFloat(&buf, 0.9999999));
    try std.testing.expectEqualStrings("1.23456789012346", formatCompactFloat(&buf, 1.234567890123456));
    try std.testing.expectEqualStrings("1796597347.33", formatCompactFloat(&buf, 1_796_597_347.33));
    try std.testing.expectEqualStrings("1e-7", formatCompactFloat(&buf, 1.0e-7));
    try std.testing.expectEqualStrings("-2.5e-8", formatCompactFloat(&buf, -2.5e-8));
    const sub_s = formatCompactFloat(&buf, 5.0e-324);
    try std.testing.expect(std.mem.startsWith(u8, sub_s, "4.9406564584124"));
    try std.testing.expect(std.mem.endsWith(u8, sub_s, "e-324"));
    try std.testing.expectEqual(@as(f64, 5.0e-324), try std.fmt.parseFloat(f64, sub_s));
    try std.testing.expectEqualStrings("1e+15", formatCompactFloat(&buf, 1.0e15));
    try std.testing.expectEqualStrings("1.23e+20", formatCompactFloat(&buf, 1.23e20));
    try std.testing.expect(std.mem.startsWith(u8, formatCompactFloat(&buf, std.math.floatMax(f64)), "1.7976931348623"));
}

test "writeJsonValue escaping round-trip and 200-level deep tree bound" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const weird = "a\"b\\c\x08\x0c\n\r\t\x00\x1f日本語🚀";
    var obj: ObjectMap = .empty;
    try putString(aa, &obj, "s", weird);
    try putFloat(aa, &obj, "f", 1.25);
    try putFloat(aa, &obj, "nan", std.math.nan(f64));
    try putInt(aa, &obj, "i", -42);
    try putBool(aa, &obj, "b", false);
    const val = Value{ .object = obj };

    const min_json = try stringify(aa, val);
    try std.testing.expect(std.mem.indexOf(u8, min_json, "\\\"b\\\\c\\b\\f\\n\\r\\t\\u0000\\u001f日本語🚀") != null);
    try std.testing.expect(std.mem.indexOf(u8, min_json, "\"nan\":null") != null);

    const parsed_min = try parseLeaky(aa, min_json);
    try std.testing.expectEqualStrings(weird, getString(parsed_min, "s").?);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), getFloat(parsed_min, "f").?, 1e-9);
    try std.testing.expect(parsed_min.object.get("nan").? == .null);

    const pretty_json = try stringifyPretty(aa, val);
    const parsed_pretty = try parseLeaky(aa, pretty_json);
    try std.testing.expectEqualStrings(weird, getString(parsed_pretty, "s").?);

    const sorted_json = try stringifySorted(aa, val);
    const parsed_sorted = try parseLeaky(aa, sorted_json);
    try std.testing.expectEqualStrings(weird, getString(parsed_sorted, "s").?);

    var deep: Value = .{ .string = "leaf" };
    for (0..200) |_| {
        var wrap = Array.init(aa);
        try wrap.append(deep);
        deep = .{ .array = wrap };
    }
    try std.testing.expect(exceedsMaxDepth(deep, MAX_JSON_DEPTH));
    try std.testing.expect(!exceedsMaxDepth(val, MAX_JSON_DEPTH));

    const cloned = try clone(aa, deep);
    try std.testing.expect(!exceedsMaxDepth(cloned, MAX_JSON_DEPTH));

    const deep_min = try stringify(aa, deep);
    const deep_pretty = try stringifyPretty(aa, deep);
    const deep_sorted = try stringifySorted(aa, deep);
    try std.testing.expect(std.mem.indexOf(u8, deep_min, "null") != null);
    try std.testing.expect(std.mem.indexOf(u8, deep_pretty, "null") != null);
    try std.testing.expect(std.mem.indexOf(u8, deep_sorted, "null") != null);

    _ = try parseLeaky(aa, deep_min);
    _ = try parseLeaky(aa, deep_pretty);
    _ = try parseLeaky(aa, deep_sorted);
}

test "stringifyObjectExcludingKey, stringifyObjectWithRawArray, and zero-alloc scanner helpers" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const src = try parseLeaky(aa, "{\"type\":\"message\",\"id\":\"msg_1\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"hi\"}]}");
    const excluded = try stringifyObjectExcludingKey(gpa, src.object, "id");
    defer gpa.free(excluded);
    try std.testing.expectEqualStrings(
        "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"hi\"}]}",
        excluded,
    );

    var frame: ObjectMap = .empty;
    try putString(aa, &frame, "model", "gpt-6");
    try putString(aa, &frame, "input", "<items>");
    try putBool(aa, &frame, "stream", true);
    const spliced = try stringifyObjectWithRawArray(gpa, frame, "input", &.{
        "{\"a\":1}",
        "{\"b\":\"two\"}",
    });
    defer gpa.free(spliced);
    try std.testing.expectEqualStrings(
        "{\"model\":\"gpt-6\",\"input\":[{\"a\":1},{\"b\":\"two\"}],\"stream\":true}",
        spliced,
    );

    const sample = "{\"k\":\"plain\",\"e\":\"hi\\n\\\"world\\\"\\u2014ok\",\"n\":42}";
    var fba_buf: [SCANNER_STACK_BYTES]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    var scanner = std.json.Scanner.initCompleteInput(fba.allocator(), sample);
    try std.testing.expectEqual(std.json.Token.object_begin, try scanner.next());
    try std.testing.expectEqualStrings("k", scanSimpleKey(&scanner).?);
    var str_buf: [64]u8 = undefined;
    const plain = scanStringInto(&scanner, &str_buf).?;
    try std.testing.expectEqualStrings("plain", plain);
    try std.testing.expect(@intFromPtr(plain.ptr) >= @intFromPtr(sample.ptr) and
        @intFromPtr(plain.ptr) < @intFromPtr(sample.ptr) + sample.len);

    try std.testing.expectEqualStrings("e", scanSimpleKey(&scanner).?);
    const esc = scanStringInto(&scanner, &str_buf).?;
    try std.testing.expectEqualStrings("hi\n\"world\"\u{2014}ok", esc);

    try std.testing.expectEqualStrings("n", scanSimpleKey(&scanner).?);
    try std.testing.expectEqual(@as(i64, 42), scanInt(&scanner).?);
    try std.testing.expectEqual(std.json.Token.object_end, try scanner.next());
    try std.testing.expectEqual(std.json.Token.end_of_document, try scanner.next());

    var fba2 = std.heap.FixedBufferAllocator.init(&fba_buf);
    var s2 = std.json.Scanner.initCompleteInput(fba2.allocator(), "\"a\\nb\\nc\\nd\"");
    var tiny_buf: [3]u8 = undefined;
    try std.testing.expect(scanStringInto(&s2, &tiny_buf) == null);
}

test "getInt bounds non-finite and out-of-range floats and case-insensitive helpers work" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    var obj: ObjectMap = .empty;
    try putFloat(aa, &obj, "huge_pos", 1e30);
    try putFloat(aa, &obj, "huge_neg", -1e30);
    try putFloat(aa, &obj, "nan", std.math.nan(f64));
    try putFloat(aa, &obj, "inf", std.math.inf(f64));
    try putFloat(aa, &obj, "neg_inf", -std.math.inf(f64));
    try putFloat(aa, &obj, "at_max_excl", 9223372036854775808.0);
    try putFloat(aa, &obj, "at_min", -9223372036854775808.0);
    try putFloat(aa, &obj, "ok_float", 42.9);
    try putInt(aa, &obj, "ok_int", -7);

    const v = Value{ .object = obj };
    try std.testing.expectEqual(@as(?i64, null), getInt(v, "huge_pos"));
    try std.testing.expectEqual(@as(?i64, null), getInt(v, "huge_neg"));
    try std.testing.expectEqual(@as(?i64, null), getInt(v, "nan"));
    try std.testing.expectEqual(@as(?i64, null), getInt(v, "inf"));
    try std.testing.expectEqual(@as(?i64, null), getInt(v, "neg_inf"));
    try std.testing.expectEqual(@as(?i64, null), getInt(v, "at_max_excl"));
    try std.testing.expectEqual(@as(?i64, std.math.minInt(i64)), getInt(v, "at_min"));
    try std.testing.expectEqual(@as(?i64, 42), getInt(v, "ok_float"));
    try std.testing.expectEqual(@as(?i64, -7), getInt(v, "ok_int"));

    try std.testing.expect(startsWithIgnoreCase("Claude-Opus", "claude-"));
    try std.testing.expect(!startsWithIgnoreCase("gpt", "claude-"));
    try std.testing.expect(endsWithIgnoreCase("API.CEREBRAS.AI", "cerebras.ai"));
    try std.testing.expectEqual(@as(?usize, 3), indexOfIgnoreCase("gw-Claude-5", "claude-"));
    try std.testing.expectEqual(@as(?usize, 0), indexOfIgnoreCase("abc", ""));
    try std.testing.expectEqual(@as(?usize, null), indexOfIgnoreCase("abc", "abcd"));
}

test "writeAny, stringifyAny, and binary sha256 digest helpers" {
    const gpa = std.testing.allocator;

    const Kind = enum { alpha, beta_two };
    const Inner = struct {
        ok: bool,
        opt_present: ?i32 = null,
        opt_missing: ?[]const u8 = null,
        raw: ?Raw = null,
    };
    const Outer = struct {
        kind: Kind,
        name: []const u8,
        count: i64,
        ratio: f64,
        nan_val: f64,
        nums: []const u32,
        inner: Inner,
        skipped: ?u64 = null,
        val: Value,
    };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const parsed_val = try parseLeaky(arena.allocator(), "{\"k\":[1,true]}");

    const encoded = try stringifyAny(gpa, Outer{
        .kind = .beta_two,
        .name = "a\"b\nc",
        .count = -7,
        .ratio = 1.25,
        .nan_val = std.math.nan(f64),
        .nums = &.{ 10, 20 },
        .inner = .{
            .ok = true,
            .opt_present = 42,
            .opt_missing = null,
            .raw = .{ .bytes = "[1,2]" },
        },
        .val = parsed_val,
    });
    defer gpa.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"beta_two\",\"name\":\"a\\\"b\\nc\",\"count\":-7,\"ratio\":1.25,\"nan_val\":null,\"nums\":[10,20],\"inner\":{\"ok\":true,\"opt_present\":42,\"raw\":[1,2]},\"val\":{\"k\":[1,true]}}",
        encoded,
    );

    const opt_slice: []const ?i32 = &.{ 1, null, 3 };
    const tuple_json = try stringifyAny(gpa, .{ opt_slice, null, @as(?i32, null), [3]u8{ 'x', 'y', 'z' }, [2]u16{ 7, 8 }, .gamma });
    defer gpa.free(tuple_json);
    try std.testing.expectEqualStrings("[[1,null,3],null,null,\"xyz\",[7,8],\"gamma\"]", tuple_json);

    const explicit_null_obj = try stringifyAny(gpa, .{ .a = 1, .b = null, .c = @as(?i32, null) });
    defer gpa.free(explicit_null_obj);
    try std.testing.expectEqualStrings("{\"a\":1,\"b\":null}", explicit_null_obj);

    const digest = sha256Bytes("hello");
    const hex = hexFromDigest(digest);
    try std.testing.expectEqualStrings(&sha256Hex("hello"), &hex);
    try std.testing.expectEqualSlices(u8, &digest, &digestFromHex(&hex).?);
    try std.testing.expect(digestFromHex("short") == null);
    var bad_hex = hex;
    bad_hex[0] = 'g';
    try std.testing.expect(digestFromHex(&bad_hex) == null);
}

test "fuzz json_util parse, stringify, depth cap, and scanStringInto on arbitrary bytes" {
    const Context = struct {
        fn seed(comptime data: []const u8) []const u8 {
            const encoded = comptime blk: {
                var out: [4 + data.len]u8 = undefined;
                std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
                @memcpy(out[4..], data);
                break :blk out;
            };
            return &encoded;
        }

        fn seedNested(
            comptime open: []const u8,
            comptime mid: []const u8,
            comptime close: []const u8,
            comptime depth: usize,
        ) []const u8 {
            const raw = comptime blk: {
                var out: [(open.len + close.len) * depth + mid.len]u8 = undefined;
                var pos: usize = 0;
                for (0..depth) |_| {
                    @memcpy(out[pos..][0..open.len], open);
                    pos += open.len;
                }
                @memcpy(out[pos..][0..mid.len], mid);
                pos += mid.len;
                for (0..depth) |_| {
                    @memcpy(out[pos..][0..close.len], close);
                    pos += close.len;
                }
                break :blk out;
            };
            return seed(&raw);
        }

        fn testOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
            const gpa = std.testing.allocator;
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];

            var fba_buf: [SCANNER_STACK_BYTES]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
            var scanner = std.json.Scanner.initCompleteInput(fba.allocator(), input);
            var str_buf: [64]u8 = undefined;
            _ = scanStringInto(&scanner, &str_buf);

            var fba2 = std.heap.FixedBufferAllocator.init(&fba_buf);
            var scanner2 = std.json.Scanner.initCompleteInput(fba2.allocator(), input);
            _ = scanSimpleKey(&scanner2);
            _ = scanInt(&scanner2);

            var parsed = parse(gpa, input) catch return;
            defer parsed.deinit();

            _ = exceedsMaxDepth(parsed.value, MAX_JSON_DEPTH);

            const min_json = try stringify(gpa, parsed.value);
            defer gpa.free(min_json);

            const pretty_json = try stringifyPretty(gpa, parsed.value);
            defer gpa.free(pretty_json);

            const sorted_json = try stringifySorted(gpa, parsed.value);
            defer gpa.free(sorted_json);

            var reparsed = try parse(gpa, min_json);
            defer reparsed.deinit();
            try std.testing.expect(!exceedsMaxDepth(reparsed.value, MAX_JSON_DEPTH));

            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const cloned = try clone(arena.allocator(), parsed.value);
            try std.testing.expect(!exceedsMaxDepth(cloned, MAX_JSON_DEPTH));
        }
    };

    try std.testing.fuzz(Context{}, Context.testOne, .{
        .corpus = &.{
            Context.seed(""),
            Context.seed("null"),
            Context.seed("{\"z\":1,\"a\":[true,false,-0.0,1.25,1e-308,1e308],\"s\":\"hi\\n\\\"\\\\\\u2014\\u0000\"}"),
            Context.seed("\"escaped\\t\\r\\n\\b\\f\\\\\\\"\\u0041\""),
            Context.seedNested("[", "1", "]", 70),
            Context.seedNested("{\"a\":", "0", "}", 70),
            Context.seed("{\"unterminated\":\"abc\\"),
            Context.seed("[1,2,,]"),
        },
    });
}
