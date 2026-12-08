const std = @import("std");
const core = @import("core");
const config = @import("config.zig");
const mux_mod = @import("mux.zig");
const daemon = @import("daemon.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const Value = config.Value;
const DaemonMux = mux_mod.DaemonMux;

pub const BatchTarget = union(enum) {
    socket: []const u8,
    direct: *DaemonMux,
};

const BatchQueue = struct {
    allocator: Allocator,
    io: Io,
    target: BatchTarget,
    timeout_s: f64,
    out_buf: ?*std.ArrayList(u8),

    mutex: Io.Mutex = .init,
    not_empty: Io.Condition = .init,
    not_full: Io.Condition = .init,
    out_mutex: Io.Mutex = .init,
    out_oom: std.atomic.Value(bool) = .init(false),

    items: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    max_queued: usize,
    eof: bool = false,

    fn compactLocked(self: *BatchQueue) void {
        if (self.head == 0) return;
        if (self.head >= self.items.items.len) {
            self.items.clearRetainingCapacity();
            self.head = 0;
        } else if (self.head >= self.max_queued) {
            const remaining = self.items.items.len - self.head;
            std.mem.copyForwards([]u8, self.items.items[0..remaining], self.items.items[self.head..]);
            self.items.items.len = remaining;
            self.head = 0;
        }
    }

    fn pushLine(self: *BatchQueue, owned_line: []u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        while (self.items.items.len - self.head >= self.max_queued) {
            self.not_full.waitUncancelable(self.io, &self.mutex);
        }
        self.compactLocked();
        try self.items.append(self.allocator, owned_line);
        self.not_empty.signal(self.io);
    }

    fn emitLine(self: *BatchQueue, line: []const u8) void {
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
        if (self.out_buf) |ob| {
            ob.appendSlice(self.allocator, line) catch {
                self.out_oom.store(true, .seq_cst);
            };
        } else {
            config.writeStdout(self.io, line);
        }
    }
};

fn batchWorkerMain(q: *BatchQueue) void {
    while (true) {
        q.mutex.lockUncancelable(q.io);
        while (q.head >= q.items.items.len and !q.eof) {
            q.not_empty.waitUncancelable(q.io, &q.mutex);
        }
        if (q.head >= q.items.items.len and q.eof) {
            q.mutex.unlock(q.io);
            return;
        }
        const line = q.items.items[q.head];
        q.head += 1;
        q.compactLocked();
        q.not_full.signal(q.io);
        q.mutex.unlock(q.io);

        defer q.allocator.free(line);

        const out_opt: ?[]u8 = processBatchLine(q.allocator, q.io, q.target, q.timeout_s, line) catch null;
        if (out_opt) |out_line| {
            defer q.allocator.free(out_line);
            q.emitLine(out_line);
        } else {
            q.emitLine("{\"id\":null,\"ok\":false,\"error\":\"out of memory\"}\n");
        }
    }
}

/// Streams NDJSON tool call requests (from `input_override` if non-null, else stdin)
/// through up to `concurrency_raw` (clamped 1..32) parallel workers against `target`.
/// Writes one NDJSON result line per non-blank request (mutex-serialized) to
/// `out_buf` if provided, else stdout.
pub fn runBatch(
    allocator: Allocator,
    io: Io,
    target: BatchTarget,
    input_override: ?[]const u8,
    concurrency_raw: usize,
    timeout_s: f64,
    out_buf: ?*std.ArrayList(u8),
) !void {
    const concurrency: usize = std.math.clamp(concurrency_raw, 1, config.MAX_BATCH_CONCURRENCY);

    var q = BatchQueue{
        .allocator = allocator,
        .io = io,
        .target = target,
        .timeout_s = timeout_s,
        .out_buf = out_buf,
        .max_queued = concurrency * 4,
    };

    var threads: [config.MAX_BATCH_CONCURRENCY]?std.Thread = @splat(null);
    var spawned: usize = 0;
    var workers_joined = false;

    defer {
        if (!workers_joined) {
            q.mutex.lockUncancelable(io);
            q.eof = true;
            q.not_empty.broadcast(io);
            q.mutex.unlock(io);

            for (threads[0..spawned]) |th_opt| {
                if (th_opt) |th| th.join();
            }
        }
        for (q.items.items[q.head..]) |rem| allocator.free(rem);
        q.items.deinit(allocator);
    }

    const EnqueueHelper = struct {
        fn enqueue(
            alloc: Allocator,
            queue: *BatchQueue,
            thread_slots: *[config.MAX_BATCH_CONCURRENCY]?std.Thread,
            spawned_cnt: *usize,
            max_workers: usize,
            raw_line: []const u8,
        ) !void {
            const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
            if (trimmed.len == 0) return;

            if (spawned_cnt.* < max_workers) {
                thread_slots[spawned_cnt.*] = try std.Thread.spawn(.{}, batchWorkerMain, .{queue});
                spawned_cnt.* += 1;
            }

            const owned = try alloc.dupe(u8, trimmed);
            errdefer alloc.free(owned);
            try queue.pushLine(owned);
        }
    };

    if (input_override) |raw_input| {
        var it = std.mem.splitScalar(u8, raw_input, '\n');
        while (it.next()) |line| {
            try EnqueueHelper.enqueue(allocator, &q, &threads, &spawned, concurrency, line);
        }
    } else {
        // Stream incrementally from stdin so interactive / piped CodeMode scripts work without waiting for EOF.
        const stdin_file = Io.File.stdin();
        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(allocator);
        var oversize = false;
        var tmp: [4096]u8 = undefined;

        while (true) {
            var slices = [_][]u8{&tmp};
            const n = stdin_file.readStreaming(io, &slices) catch |err| switch (err) {
                error.EndOfStream => break,
                else => |e| return e,
            };
            if (n == 0) break;

            var chunk: []const u8 = tmp[0..n];
            while (chunk.len > 0) {
                if (std.mem.indexOfScalar(u8, chunk, '\n')) |nl| {
                    const seg = chunk[0..nl];
                    chunk = chunk[nl + 1 ..];
                    if (oversize or line_buf.items.len + seg.len > config.MAX_LINE_BYTES) {
                        line_buf.clearRetainingCapacity();
                        oversize = false;
                        q.emitLine("{\"id\":null,\"ok\":false,\"error\":\"request line exceeded maximum length\"}\n");
                    } else {
                        try line_buf.appendSlice(allocator, seg);
                        try EnqueueHelper.enqueue(allocator, &q, &threads, &spawned, concurrency, line_buf.items);
                        line_buf.clearRetainingCapacity();
                    }
                } else {
                    if (!oversize) {
                        if (line_buf.items.len + chunk.len > config.MAX_LINE_BYTES) {
                            line_buf.clearRetainingCapacity();
                            oversize = true;
                        } else {
                            try line_buf.appendSlice(allocator, chunk);
                        }
                    }
                    break;
                }
            }
        }

        if (oversize) {
            q.emitLine("{\"id\":null,\"ok\":false,\"error\":\"request line exceeded maximum length\"}\n");
        } else if (line_buf.items.len > 0) {
            try EnqueueHelper.enqueue(allocator, &q, &threads, &spawned, concurrency, line_buf.items);
        }
    }

    // Signal EOF and join all workers before checking for buffered-output OOM.
    q.mutex.lockUncancelable(io);
    q.eof = true;
    q.not_empty.broadcast(io);
    q.mutex.unlock(io);

    for (threads[0..spawned]) |th_opt| {
        if (th_opt) |th| th.join();
    }
    workers_joined = true;

    if (q.out_oom.load(.seq_cst)) return error.OutOfMemory;
}

fn processBatchLine(
    allocator: Allocator,
    io: Io,
    target: BatchTarget,
    default_timeout_s: f64,
    raw_line: []const u8,
) ![]u8 {
    var parsed = json_util.parse(allocator, raw_line) catch {
        return encodeBatchError(allocator, .null, "invalid JSON request line");
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return encodeBatchError(allocator, .null, "batch request line must be a JSON object");
    }

    const id_val: Value = parsed.value.object.get("id") orelse .null;
    const tool_name = json_util.getString(parsed.value, "tool") orelse "";
    if (tool_name.len == 0) {
        return encodeBatchError(allocator, id_val, "missing or empty 'tool' field");
    }

    const raw_args = parsed.value.object.get("args") orelse parsed.value.object.get("arguments");
    const args_val: Value = if (raw_args) |rv| blk: {
        if (rv == .null) break :blk json_util.newObject();
        if (rv != .object) {
            return encodeBatchError(allocator, id_val, "'args' must be a JSON object");
        }
        break :blk rv;
    } else json_util.newObject();

    var req_timeout: f64 = default_timeout_s;
    if (parsed.value.object.get("timeout")) |tv| {
        switch (tv) {
            .float => |f| if (std.math.isFinite(f) and f > 0) {
                req_timeout = f;
            },
            .integer => |n| if (n > 0) {
                req_timeout = @floatFromInt(n);
            },
            else => {},
        }
    }

    var err_msg: ?[]u8 = null;
    defer if (err_msg) |e| allocator.free(e);

    switch (target) {
        .socket => |sock_path| {
            var payload_buf: Io.Writer.Allocating = .init(allocator);
            defer payload_buf.deinit();
            try payload_buf.writer.writeAll("{\"op\":\"call\",\"tool\":");
            try std.json.Stringify.value(tool_name, .{}, &payload_buf.writer);
            try payload_buf.writer.writeAll(",\"arguments\":");
            try std.json.Stringify.value(args_val, .{}, &payload_buf.writer);
            try payload_buf.writer.print(",\"timeout\":{d}}}", .{req_timeout});

            var resp = daemon.sockCall(allocator, io, sock_path, payload_buf.written(), req_timeout + 2.0, &err_msg) catch |err| {
                return encodeBatchError(allocator, id_val, err_msg orelse @errorName(err));
            };
            defer resp.deinit();

            const res_val: Value = if (resp.value == .object)
                (resp.value.object.get("result") orelse json_util.newObject())
            else
                json_util.newObject();
            return encodeBatchOk(allocator, id_val, res_val);
        },
        .direct => |mux| {
            var res = mux.callTool(allocator, tool_name, args_val, req_timeout, &err_msg) catch |err| {
                return encodeBatchError(allocator, id_val, err_msg orelse @errorName(err));
            };
            defer res.deinit();

            return encodeBatchOk(allocator, id_val, res.value);
        },
    }
}

fn encodeBatchOk(allocator: Allocator, id_val: Value, result_val: Value) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"id\":");
    try std.json.Stringify.value(id_val, .{}, &out.writer);
    try out.writer.writeAll(",\"ok\":true,\"result\":");
    try std.json.Stringify.value(result_val, .{}, &out.writer);
    try out.writer.writeAll("}\n");
    return out.toOwnedSlice();
}

fn encodeBatchError(allocator: Allocator, id_val: Value, err_msg: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"id\":");
    try std.json.Stringify.value(id_val, .{}, &out.writer);
    try out.writer.writeAll(",\"ok\":false,\"error\":");
    try std.json.Stringify.value(err_msg, .{}, &out.writer);
    try out.writer.writeAll("}\n");
    return out.toOwnedSlice();
}
