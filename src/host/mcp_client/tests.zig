const std = @import("std");
const core = @import("core");
const native = @import("native");
const http_server = @import("../http_server.zig");
const config = @import("config.zig");
const transport = @import("transport.zig");
const daemon = @import("daemon.zig");
const batch = @import("batch.zig");
const cli = @import("cli.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const store = native.store;
const KV = config.KV;
const ServerSpec = config.ServerSpec;
const McpClient = transport.McpClient;

const TestHttpReq = struct {
    head: http_server.RequestHeadSnapshot,
    body: []u8,

    fn read(allocator: Allocator, io: Io, conn: Io.net.Stream) !TestHttpReq {
        var rbuf: [16 * 1024]u8 = undefined;
        var wbuf: [1024]u8 = undefined;
        var sr = conn.reader(io, &rbuf);
        var sw = conn.writer(io, &wbuf);
        var srv = std.http.Server.init(&sr.interface, &sw.interface);
        var req = try srv.receiveHead();
        var head = try http_server.RequestHeadSnapshot.snapshot(allocator, &req);
        errdefer head.deinit(allocator);
        const body = try http_server.readServerRequestBody(allocator, &req, 1024 * 1024);
        return .{ .head = head, .body = body };
    }

    fn deinit(self: *TestHttpReq, allocator: Allocator) void {
        self.head.deinit(allocator);
        allocator.free(self.body);
    }

    fn header(self: *const TestHttpReq, name: []const u8) ?[]const u8 {
        return self.head.header(name);
    }
};

test "Stdio McpClient initialize, server ping/-32601, paginated tools/list, tools/call & isError" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const mock_script =
        \\echo "startup banner noise"
        \\echo "server stderr diagnostic" >&2
        \\ping_ok=0
        \\unsupported_ok=0
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","serverInfo":{"name":"sh-mock"}}}\n'
        \\      ;;
        \\    *'"method":"notifications/initialized"'*)
        \\      ;;
        \\    *'"method":"tools/list"'*'"cursor":"page2"'*)
        \\      printf '{"jsonrpc":"2.0","id":3,"result":{"tools":[{"name":"fail_tool","description":"Always fails","inputSchema":{"type":"object"}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":99,"method":"ping"}\n'
        \\      IFS= read -r ping_reply
        \\      case "$ping_reply" in *'"id":99'*'"result":{}'*) ping_ok=1 ;; esac
        \\      printf '{"jsonrpc":"2.0","id":"srv-2","method":"sampling/createMessage"}\n'
        \\      IFS= read -r unsup_reply
        \\      case "$unsup_reply" in *'"id":"srv-2"'*'-32601'*) unsupported_ok=1 ;; esac
        \\      printf '{"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}\n'
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"echo_env","description":"Echoes secret","inputSchema":{"type":"object"}}],"nextCursor":"page2"}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*'"name":"echo_env"'*)
        \\      printf '{"jsonrpc":"2.0","id":4,"result":{"content":[{"type":"text","text":"env=%s ping=%s unsup=%s"}],"isError":false}}\n' "$MOCK_SECRET" "$ping_ok" "$unsupported_ok"
        \\      ;;
        \\    *'"method":"tools/call"'*'"name":"fail_tool"'*)
        \\      printf '{"jsonrpc":"2.0","id":5,"result":{"content":[{"type":"text","text":"boom failed"}],"isError":true}}\n'
        \\      ;;
        \\  esac
        \\done
    ;

    var env_map = try std.testing.environ.createMap(gpa);
    defer env_map.deinit();
    try env_map.put("TEST_TOKEN", "expanded-42");

    var spec = ServerSpec{
        .command = try gpa.dupe(u8, "/bin/sh"),
        .args = blk: {
            var a = try gpa.alloc([]u8, 2);
            a[0] = try gpa.dupe(u8, "-c");
            a[1] = try gpa.dupe(u8, mock_script);
            break :blk a;
        },
        .env = blk: {
            var e = try gpa.alloc(KV, 1);
            e[0] = .{
                .key = try gpa.dupe(u8, "MOCK_SECRET"),
                .value = try gpa.dupe(u8, "${TEST_TOKEN}"),
            };
            break :blk e;
        },
    };
    defer spec.deinit(gpa);

    var client = try McpClient.init(gpa, io, "mock-stdio", &spec, &env_map, 10_000);
    defer client.deinit();
    try client.initialize();

    // Paginated tools/list across 2 pages (plus server ping + unsupported request handling)
    var tools = try client.listTools(gpa);
    defer tools.deinit();
    try std.testing.expectEqual(@as(usize, 2), tools.value.array.items.len);
    try std.testing.expectEqualStrings("echo_env", json_util.getString(tools.value.array.items[0], "name").?);
    try std.testing.expectEqualStrings("fail_tool", json_util.getString(tools.value.array.items[1], "name").?);

    // tools/call success + verify env expansion + ping/unsupported reply confirmation
    var empty_args = try json_util.parse(gpa, "{}");
    defer empty_args.deinit();
    var res_ok = try client.callTool(gpa, "echo_env", empty_args.value);
    defer res_ok.deinit();
    try std.testing.expectEqual(false, json_util.getBool(res_ok.value, "isError") orelse false);
    const txt_ok = try config.formatToolResult(gpa, res_ok.value);
    defer gpa.free(txt_ok);
    try std.testing.expectEqualStrings("env=expanded-42 ping=1 unsup=1", txt_ok);

    // tools/call returning isError: true
    var res_err = try client.callTool(gpa, "fail_tool", empty_args.value);
    defer res_err.deinit();
    try std.testing.expectEqual(true, json_util.getBool(res_err.value, "isError") orelse false);
    const txt_err = try config.formatToolResult(gpa, res_err.value);
    defer gpa.free(txt_err);
    try std.testing.expectEqualStrings("boom failed", txt_err);

    // Verify cursor cycle guard rejects repeated nextCursor
    const loop_script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"t"}],"nextCursor":"same-cursor"}}\n' "$id"
        \\      ;;
        \\  esac
        \\done
    ;
    var loop_spec = ServerSpec{
        .command = try gpa.dupe(u8, "/bin/sh"),
        .args = blk: {
            var a = try gpa.alloc([]u8, 2);
            a[0] = try gpa.dupe(u8, "-c");
            a[1] = try gpa.dupe(u8, loop_script);
            break :blk a;
        },
    };
    defer loop_spec.deinit(gpa);

    var loop_client = try McpClient.init(gpa, io, "loop-stdio", &loop_spec, &env_map, 10_000);
    defer loop_client.deinit();
    try loop_client.initialize();
    try std.testing.expectError(error.McpProtocolError, loop_client.listTools(gpa));
}

test "Streamable HTTP McpClient handles application/json, text/event-stream SSE, and Mcp-Session-Id" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const MockSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        saw_init_auth: bool = false,
        saw_init_accept: bool = false,
        saw_session_on_notif: bool = false,
        saw_proto_on_tools: bool = false,
        saw_session_on_call: bool = false,

        fn run(self: *@This()) !void {
            // 1. initialize -> direct application/json + Mcp-Session-Id
            {
                const conn = try self.srv.accept(self.io);
                defer conn.close(self.io);
                var req = try TestHttpReq.read(self.alloc, self.io, conn);
                defer req.deinit(self.alloc);
                self.saw_init_auth = if (req.header("authorization")) |v| std.ascii.eqlIgnoreCase(v, "bearer tok-999") else false;
                self.saw_init_accept = if (req.header("accept")) |v| std.ascii.eqlIgnoreCase(v, "application/json, text/event-stream") else false;

                const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\",\"serverInfo\":{\"name\":\"http-mock\"}}}";
                const resp = try std.fmt.allocPrint(
                    self.alloc,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: application/json\r\n" ++
                        "Mcp-Session-Id: sess-xyz-42\r\n" ++
                        "Content-Length: {d}\r\n" ++
                        "Connection: close\r\n\r\n{s}",
                    .{ body.len, body },
                );
                defer self.alloc.free(resp);
                try http_server.writeAllStream(self.io, conn, resp);
            }

            // 2. notifications/initialized -> 202 Accepted
            {
                const conn = try self.srv.accept(self.io);
                defer conn.close(self.io);
                var req = try TestHttpReq.read(self.alloc, self.io, conn);
                defer req.deinit(self.alloc);
                self.saw_session_on_notif = if (req.header("mcp-session-id")) |v| std.mem.eql(u8, v, "sess-xyz-42") else false;
                try http_server.writeAllStream(self.io, conn, "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            }

            // 3. tools/list -> text/event-stream SSE (notification + response across chunks)
            {
                const conn = try self.srv.accept(self.io);
                defer conn.close(self.io);
                var req = try TestHttpReq.read(self.alloc, self.io, conn);
                defer req.deinit(self.alloc);
                const proto_ok = if (req.header("mcp-protocol-version")) |v| std.mem.eql(u8, v, "2025-06-18") else false;
                const sid_ok = if (req.header("mcp-session-id")) |v| std.mem.eql(u8, v, "sess-xyz-42") else false;
                self.saw_proto_on_tools = proto_ok and sid_ok;

                const ev1 = "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"p\":1}}\r\n\r\n";
                const ev2 = "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"lookup\",\"description\":\"Lookup docs\"}]}}\r\n\r\n";
                const resp = try std.fmt.allocPrint(
                    self.alloc,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream; charset=utf-8\r\n" ++
                        "Transfer-Encoding: chunked\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "{x}\r\n{s}\r\n{x}\r\n{s}\r\n0\r\n\r\n",
                    .{ ev1.len, ev1, ev2.len, ev2 },
                );
                defer self.alloc.free(resp);
                try http_server.writeAllStream(self.io, conn, resp);
            }

            // 4. tools/call -> text/event-stream SSE returning text + image + resource_link
            {
                const conn = try self.srv.accept(self.io);
                defer conn.close(self.io);
                var req = try TestHttpReq.read(self.alloc, self.io, conn);
                defer req.deinit(self.alloc);
                self.saw_session_on_call = if (req.header("mcp-session-id")) |v| std.mem.eql(u8, v, "sess-xyz-42") else false;

                const sse_body =
                    ": keepalive\n" ++
                    "data: {\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"found doc\"},{\"type\":\"image\",\"mimeType\":\"image/webp\",\"data\":\"AA==\"},{\"type\":\"resource_link\",\"uri\":\"https://docs.example/1\"}]}}\n\n";
                const resp = try std.fmt.allocPrint(
                    self.alloc,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Content-Length: {d}\r\n" ++
                        "Connection: close\r\n\r\n{s}",
                    .{ sse_body.len, sse_body },
                );
                defer self.alloc.free(resp);
                try http_server.writeAllStream(self.io, conn, resp);
            }
        }
    };

    var msrv = MockSrv{ .srv = &server, .io = io, .alloc = gpa };
    var future = try io.concurrent(MockSrv.run, .{&msrv});

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("HTTP_TOK", "tok-999");

    var spec = ServerSpec{
        .url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/mcp", .{port}),
        .headers = blk: {
            var h = try gpa.alloc(KV, 1);
            h[0] = .{
                .key = try gpa.dupe(u8, "Authorization"),
                .value = try gpa.dupe(u8, "Bearer ${HTTP_TOK}"),
            };
            break :blk h;
        },
    };
    defer spec.deinit(gpa);

    var client = try McpClient.init(gpa, io, "mock-http", &spec, &env_map, 10_000);
    defer client.deinit();

    try client.initialize();

    var tools = try client.listTools(gpa);
    defer tools.deinit();
    try std.testing.expectEqual(@as(usize, 1), tools.value.array.items.len);
    try std.testing.expectEqualStrings("lookup", json_util.getString(tools.value.array.items[0], "name").?);

    var call_args = try json_util.parse(gpa, "{\"q\":\"zig\"}");
    defer call_args.deinit();
    var res = try client.callTool(gpa, "lookup", call_args.value);
    defer res.deinit();

    try future.await(io);

    try std.testing.expect(msrv.saw_init_auth);
    try std.testing.expect(msrv.saw_init_accept);
    try std.testing.expect(msrv.saw_session_on_notif);
    try std.testing.expect(msrv.saw_proto_on_tools);
    try std.testing.expect(msrv.saw_session_on_call);

    const formatted = try config.formatToolResult(gpa, res.value);
    defer gpa.free(formatted);
    try std.testing.expectEqualStrings("found doc\n[image (image/webp)]\n[resource https://docs.example/1]", formatted);
}

test "Multiplexed cmdDaemon + runBatch executes 6 async stdio calls in parallel (< 450ms) leak-free" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_home = try std.fmt.allocPrint(gpa, "/tmp/hz-mux-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_home);
        gpa.free(tmp_home);
    }

    // Async stdio MCP server: each tools/call sleeps 120ms concurrently in a background subshell,
    // and item-3 also emits a server-initiated ping to verify ping auto-reply during multiplexing.
    const async_script =
        \\while IFS= read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18"}}\n' "$id"
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"slow_echo","description":"Sleeps 120ms then echoes key"}]}}\n' "$id"
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      key=$(printf '%s' "$line" | sed -n 's/.*"key":"\([^"]*\)".*/\1/p')
        \\      if [ "$key" = "item-3" ]; then
        \\        printf '{"jsonrpc":"2.0","id":999,"method":"ping"}\n'
        \\      fi
        \\      (
        \\        sleep 0.12
        \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"echo:%s"}]}}\n' "$id" "$key"
        \\      ) &
        \\      ;;
        \\  esac
        \\done
        \\wait
    ;

    var env_map = try std.testing.environ.createMap(gpa);
    defer env_map.deinit();
    try env_map.put("HANDZ_HOME", tmp_home);

    try std.testing.expectEqual(@as(u8, 0), try cli.cmdMcp(gpa, io, &env_map, &.{
        "add", "async_srv", "--", "/bin/sh", "-c", async_script,
    }));

    const servers = try config.loadConfiguredServers(gpa, io, tmp_home);
    defer config.freeNamedServers(gpa, servers);
    const spec = config.findServer(servers, "async_srv").?;

    const spath = try daemon.socketPath(gpa, io, tmp_home, "async_srv", spec, &env_map);
    defer gpa.free(spath);

    const DaemonRunner = struct {
        alloc: Allocator,
        io: Io,
        env: *const std.process.Environ.Map,
        rc: u8 = 255,

        fn run(self: *@This()) void {
            self.rc = cli.cmdMcp(self.alloc, self.io, self.env, &.{ "_daemon", "async_srv", "--idle", "15" }) catch 254;
        }
    };

    var dr = DaemonRunner{ .alloc = gpa, .io = io, .env = &env_map };
    const daemon_thread = try std.Thread.spawn(.{}, DaemonRunner.run, .{&dr});
    defer {
        if (daemon.sockCall(gpa, io, spath, "{\"op\":\"stop\"}", 2_000, null)) |r_val| {
            var r = r_val;
            r.deinit();
        } else |_| {}
        daemon_thread.join();
    }

    // Wait until multiplexed daemon is warm and answering ping.
    var ready = false;
    var tries: usize = 0;
    while (tries < 80) : (tries += 1) {
        if (daemon.sockCall(gpa, io, spath, "{\"op\":\"ping\"}", 2_000, null)) |p_val| {
            var p = p_val;
            p.deinit();
            ready = true;
            break;
        } else |_| {
            io.sleep(.fromMilliseconds(25), .awake) catch {};
        }
    }
    try std.testing.expect(ready);

    // Dispatch 6 calls concurrently (mixing integer & string IDs, "args" & "arguments", and blank lines).
    const batch_input =
        \\{"id":1,"tool":"slow_echo","args":{"key":"item-1"}}
        \\
        \\{"id":2,"tool":"slow_echo","arguments":{"key":"item-2"}}
        \\{"id":"req-3","tool":"slow_echo","args":{"key":"item-3"}}
        \\   
        \\{"id":4,"tool":"slow_echo","arguments":{"key":"item-4"}}
        \\{"id":"req-5","tool":"slow_echo","args":{"key":"item-5"}}
        \\{"id":6,"tool":"slow_echo","arguments":{"key":"item-6"}}
        \\
    ;

    var batch_out: std.ArrayList(u8) = .empty;
    defer batch_out.deinit(gpa);

    const start_ts = Io.Clock.awake.now(io);
    try batch.runBatch(gpa, io, .{ .socket = spath }, batch_input, 6, 10_000, &batch_out);
    const elapsed_ms: i64 = @intCast(@divTrunc(start_ts.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));

    // Serial 6 x 120ms would be >= 720ms; parallel multiplexing must complete well under 450ms.
    try std.testing.expect(elapsed_ms < 450);

    var seen: [6]bool = @splat(false);
    var line_count: usize = 0;
    var it = std.mem.splitScalar(u8, batch_out.items, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        line_count += 1;

        var parsed = try json_util.parse(gpa, line);
        defer parsed.deinit();
        try std.testing.expectEqual(true, json_util.getBool(parsed.value, "ok") orelse false);

        const res_val = parsed.value.object.get("result").?;
        const txt = try config.formatToolResult(gpa, res_val);
        defer gpa.free(txt);

        const id_val = parsed.value.object.get("id").?;
        if (id_val == .integer and id_val.integer == 1) {
            try std.testing.expectEqualStrings("echo:item-1", txt);
            seen[0] = true;
        } else if (id_val == .integer and id_val.integer == 2) {
            try std.testing.expectEqualStrings("echo:item-2", txt);
            seen[1] = true;
        } else if (id_val == .string and std.mem.eql(u8, id_val.string, "req-3")) {
            try std.testing.expectEqualStrings("echo:item-3", txt);
            seen[2] = true;
        } else if (id_val == .integer and id_val.integer == 4) {
            try std.testing.expectEqualStrings("echo:item-4", txt);
            seen[3] = true;
        } else if (id_val == .string and std.mem.eql(u8, id_val.string, "req-5")) {
            try std.testing.expectEqualStrings("echo:item-5", txt);
            seen[4] = true;
        } else if (id_val == .integer and id_val.integer == 6) {
            try std.testing.expectEqualStrings("echo:item-6", txt);
            seen[5] = true;
        } else {
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(@as(usize, 6), line_count);
    for (seen) |s| try std.testing.expect(s);

    // Exercise `hz mcp batch` CLI end-to-end with blank lines, invalid JSON, missing tool, and valid call.
    var cli_stdout: std.ArrayList(u8) = .empty;
    defer cli_stdout.deinit(gpa);
    var cli_stderr: std.ArrayList(u8) = .empty;
    defer cli_stderr.deinit(gpa);

    config.test_stdout_buf = &cli_stdout;
    config.test_stderr_buf = &cli_stderr;
    config.test_io_alloc = gpa;
    config.test_stdin_data =
        \\
        \\not-valid-json
        \\{"id":"missing-tool","args":{}}
        \\{"id":42,"tool":"slow_echo","args":{"key":"cli-ok"}}
        \\
    ;
    defer {
        config.test_stdout_buf = null;
        config.test_stderr_buf = null;
        config.test_io_alloc = null;
        config.test_stdin_data = null;
    }

    try std.testing.expectEqual(@as(u8, 0), try cli.cmdMcp(gpa, io, &env_map, &.{
        "batch", "async_srv", "--concurrency", "4", "--timeout", "10",
    }));

    var ok_count: usize = 0;
    var err_count: usize = 0;
    var cli_it = std.mem.splitScalar(u8, cli_stdout.items, '\n');
    while (cli_it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var parsed = try json_util.parse(gpa, line);
        defer parsed.deinit();
        if (json_util.getBool(parsed.value, "ok") orelse false) {
            ok_count += 1;
            const txt = try config.formatToolResult(gpa, parsed.value.object.get("result").?);
            defer gpa.free(txt);
            try std.testing.expectEqualStrings("echo:cli-ok", txt);
        } else {
            err_count += 1;
            const emsg: []const u8 = json_util.getString(parsed.value, "error") orelse "";
            try std.testing.expect(emsg.len > 0);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), ok_count);
    try std.testing.expectEqual(@as(usize, 2), err_count);

    // Also test `--no-daemon` direct multiplexed batch mode (4 x 120ms concurrently < 450ms).
    cli_stdout.clearRetainingCapacity();
    config.test_stdin_data =
        \\{"id":1,"tool":"slow_echo","args":{"key":"d1"}}
        \\{"id":2,"tool":"slow_echo","args":{"key":"d2"}}
        \\{"id":3,"tool":"slow_echo","args":{"key":"d3"}}
        \\{"id":4,"tool":"slow_echo","args":{"key":"d4"}}
        \\
    ;
    const direct_start = Io.Clock.awake.now(io);
    try std.testing.expectEqual(@as(u8, 0), try cli.cmdMcp(gpa, io, &env_map, &.{
        "batch", "async_srv", "--no-daemon", "--concurrency=4",
    }));
    const direct_ms: i64 = @intCast(@divTrunc(direct_start.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));
    try std.testing.expect(direct_ms < 450);

    var direct_ok: usize = 0;
    var dit = std.mem.splitScalar(u8, cli_stdout.items, '\n');
    while (dit.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var parsed = try json_util.parse(gpa, line);
        defer parsed.deinit();
        try std.testing.expectEqual(true, json_util.getBool(parsed.value, "ok") orelse false);
        direct_ok += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), direct_ok);

    // Explicit clean stop and exit code 0 check
    var stop_resp = try daemon.sockCall(gpa, io, spath, "{\"op\":\"stop\"}", 2_000, null);
    stop_resp.deinit();
    var wait_i: usize = 0;
    while (wait_i < 40 and dr.rc == 255) : (wait_i += 1) {
        io.sleep(.fromMilliseconds(15), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u8, 0), dr.rc);
}

test "Multiplexed Streamable HTTP daemon executes concurrent batch calls in parallel (< 450ms) leak-free" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_home = try std.fmt.allocPrint(gpa, "/tmp/hz-hmux-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_home);
        gpa.free(tmp_home);
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var http_srv = try listen_addr.listen(io, .{ .reuse_address = true, .kernel_backlog = 32 });
    defer http_srv.deinit(io);
    const port = http_srv.socket.address.getPort();

    const ParallelHttpMock = struct {
        const Self = @This();
        const Slot = struct {
            thread: ?std.Thread = null,
            conn: Io.net.Stream = undefined,
            parent: *Self = undefined,
        };

        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        stop: std.atomic.Value(bool) = .init(false),
        calls_with_session: std.atomic.Value(usize) = .init(0),
        slots: [16]Slot = @splat(.{}),
        next_slot: usize = 0,

        fn handleConn(slot: *Slot) void {
            const self = slot.parent;
            const conn = slot.conn;
            defer conn.close(self.io);

            var req = TestHttpReq.read(self.alloc, self.io, conn) catch return;
            defer req.deinit(self.alloc);

            var parsed = json_util.parse(self.alloc, req.body) catch return;
            defer parsed.deinit();

            const method = json_util.getString(parsed.value, "method") orelse "";
            if (std.mem.eql(u8, method, "notifications/initialized")) {
                http_server.writeStreamBestEffort(self.io, conn, "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return;
            }

            const id_int: i64 = if (parsed.value.object.get("id")) |iv| (if (iv == .integer) iv.integer else 0) else 0;

            if (std.mem.eql(u8, method, "initialize")) {
                const resp_body = std.fmt.allocPrint(
                    self.alloc,
                    "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"protocolVersion\":\"2025-06-18\",\"serverInfo\":{{\"name\":\"http-mux\"}}}}}}",
                    .{id_int},
                ) catch return;
                defer self.alloc.free(resp_body);
                const resp = std.fmt.allocPrint(
                    self.alloc,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nMcp-Session-Id: http-mux-sess-7\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ resp_body.len, resp_body },
                ) catch return;
                defer self.alloc.free(resp);
                http_server.writeStreamBestEffort(self.io, conn, resp);
                return;
            }

            if (std.mem.eql(u8, method, "tools/call")) {
                const sid_ok = if (req.header("mcp-session-id")) |v| std.mem.eql(u8, v, "http-mux-sess-7") else false;
                const proto_ok = if (req.header("mcp-protocol-version")) |v| std.mem.eql(u8, v, "2025-06-18") else false;
                if (sid_ok and proto_ok) {
                    _ = self.calls_with_session.fetchAdd(1, .seq_cst);
                }

                var key_str: []const u8 = "";
                if (json_util.getObject(parsed.value, "params")) |pobj| {
                    if (pobj.get("arguments")) |aval| {
                        key_str = json_util.getString(aval, "key") orelse "";
                    }
                }

                // Sleep 120ms concurrently per request to verify parallel HTTP execution.
                self.io.sleep(.fromMilliseconds(120), .awake) catch {};

                const resp_body = std.fmt.allocPrint(
                    self.alloc,
                    "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"http:{s}\"}}]}}}}",
                    .{ id_int, key_str },
                ) catch return;
                defer self.alloc.free(resp_body);
                const resp = std.fmt.allocPrint(
                    self.alloc,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ resp_body.len, resp_body },
                ) catch return;
                defer self.alloc.free(resp);
                http_server.writeStreamBestEffort(self.io, conn, resp);
            }
        }

        fn serve(self: *@This()) void {
            while (!self.stop.load(.seq_cst)) {
                var fds = [_]std.posix.pollfd{.{
                    .fd = self.srv.socket.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&fds, 20) catch continue;
                if (ready == 0) continue;
                if ((fds[0].revents & std.posix.POLL.IN) == 0) continue;

                const conn = self.srv.accept(self.io) catch continue;
                if (self.next_slot >= self.slots.len) {
                    conn.close(self.io);
                    continue;
                }
                const slot = &self.slots[self.next_slot];
                self.next_slot += 1;
                slot.conn = conn;
                slot.parent = self;
                slot.thread = std.Thread.spawn(.{}, handleConn, .{slot}) catch {
                    conn.close(self.io);
                    continue;
                };
            }
            for (self.slots[0..self.next_slot]) |*slot| {
                if (slot.thread) |th| {
                    th.join();
                    slot.thread = null;
                }
            }
        }
    };

    var mock = ParallelHttpMock{ .srv = &http_srv, .io = io, .alloc = gpa };
    const mock_thread = try std.Thread.spawn(.{}, ParallelHttpMock.serve, .{&mock});
    defer {
        mock.stop.store(true, .seq_cst);
        mock_thread.join();
    }

    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/mcp", .{port});
    defer gpa.free(url);

    var env_map = try std.testing.environ.createMap(gpa);
    defer env_map.deinit();
    try env_map.put("HANDZ_HOME", tmp_home);

    try std.testing.expectEqual(@as(u8, 0), try cli.cmdMcp(gpa, io, &env_map, &.{
        "add", "http_mux", "--url", url,
    }));

    const servers = try config.loadConfiguredServers(gpa, io, tmp_home);
    defer config.freeNamedServers(gpa, servers);
    const spec = config.findServer(servers, "http_mux").?;
    const spath = try daemon.socketPath(gpa, io, tmp_home, "http_mux", spec, &env_map);
    defer gpa.free(spath);

    const DaemonRunner = struct {
        alloc: Allocator,
        io: Io,
        env: *const std.process.Environ.Map,
        rc: u8 = 255,

        fn run(self: *@This()) void {
            self.rc = cli.cmdMcp(self.alloc, self.io, self.env, &.{ "_daemon", "http_mux", "--idle", "15" }) catch 254;
        }
    };

    var dr = DaemonRunner{ .alloc = gpa, .io = io, .env = &env_map };
    const daemon_thread = try std.Thread.spawn(.{}, DaemonRunner.run, .{&dr});
    defer {
        if (daemon.sockCall(gpa, io, spath, "{\"op\":\"stop\"}", 2_000, null)) |r_val| {
            var r = r_val;
            r.deinit();
        } else |_| {}
        daemon_thread.join();
    }

    var ready = false;
    var tries: usize = 0;
    while (tries < 80) : (tries += 1) {
        if (daemon.sockCall(gpa, io, spath, "{\"op\":\"ping\"}", 2_000, null)) |p_val| {
            var p = p_val;
            p.deinit();
            ready = true;
            break;
        } else |_| {
            io.sleep(.fromMilliseconds(25), .awake) catch {};
        }
    }
    try std.testing.expect(ready);

    const batch_input =
        \\{"id":1,"tool":"lookup","args":{"key":"k1"}}
        \\{"id":2,"tool":"lookup","args":{"key":"k2"}}
        \\{"id":3,"tool":"lookup","args":{"key":"k3"}}
        \\{"id":4,"tool":"lookup","args":{"key":"k4"}}
        \\
    ;

    var batch_out: std.ArrayList(u8) = .empty;
    defer batch_out.deinit(gpa);

    const start_ts = Io.Clock.awake.now(io);
    try batch.runBatch(gpa, io, .{ .socket = spath }, batch_input, 4, 10_000, &batch_out);
    const elapsed_ms: i64 = @intCast(@divTrunc(start_ts.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));

    // Serial 4 x 120ms = 480ms; parallel HTTP daemon must finish well under 450ms.
    try std.testing.expect(elapsed_ms < 450);
    try std.testing.expectEqual(@as(usize, 4), mock.calls_with_session.load(.seq_cst));

    var seen: [4]bool = @splat(false);
    var it = std.mem.splitScalar(u8, batch_out.items, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var parsed = try json_util.parse(gpa, line);
        defer parsed.deinit();
        try std.testing.expectEqual(true, json_util.getBool(parsed.value, "ok") orelse false);
        const id_i = parsed.value.object.get("id").?.integer;
        const txt = try config.formatToolResult(gpa, parsed.value.object.get("result").?);
        defer gpa.free(txt);
        const expected = try std.fmt.allocPrint(gpa, "http:k{d}", .{id_i});
        defer gpa.free(expected);
        try std.testing.expectEqualStrings(expected, txt);
        seen[@intCast(id_i - 1)] = true;
    }
    for (seen) |s| try std.testing.expect(s);

    var stop_resp = try daemon.sockCall(gpa, io, spath, "{\"op\":\"stop\"}", 2_000, null);
    stop_resp.deinit();
    var wait_i: usize = 0;
    while (wait_i < 40 and dr.rc == 255) : (wait_i += 1) {
        io.sleep(.fromMilliseconds(15), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u8, 0), dr.rc);
}

test "DaemonMux wakes all concurrent pending waiters cleanly when stdio child crashes mid-flight" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_home = try std.fmt.allocPrint(gpa, "/tmp/hz-crash-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_home);
        gpa.free(tmp_home);
    }

    // Server initializes cleanly, then exits with status 7 after seeing 2 tools/call requests without replying.
    const crash_script =
        \\calls=0
        \\while IFS= read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18"}}\n' "$id"
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      calls=$((calls + 1))
        \\      if [ "$calls" -ge 2 ]; then
        \\        echo "fatal server crash" >&2
        \\        exit 7
        \\      fi
        \\      ;;
        \\  esac
        \\done
    ;

    var env_map = try std.testing.environ.createMap(gpa);
    defer env_map.deinit();

    var spec = ServerSpec{
        .command = try gpa.dupe(u8, "/bin/sh"),
        .args = blk: {
            var a = try gpa.alloc([]u8, 2);
            a[0] = try gpa.dupe(u8, "-c");
            a[1] = try gpa.dupe(u8, crash_script);
            break :blk a;
        },
    };
    defer spec.deinit(gpa);

    const spath = try daemon.socketPath(gpa, io, tmp_home, "crashy", &spec, &env_map);
    defer gpa.free(spath);

    const Runner = struct {
        alloc: Allocator,
        io: Io,
        home: []const u8,
        spec: *const ServerSpec,
        env: *const std.process.Environ.Map,
        rc: u8 = 255,

        fn run(self: *@This()) void {
            self.rc = daemon.serveDaemon(self.alloc, self.io, self.home, "crashy", self.spec, self.env, 10_000) catch 254;
        }
    };

    var r = Runner{ .alloc = gpa, .io = io, .home = tmp_home, .spec = &spec, .env = &env_map };
    const daemon_thread = try std.Thread.spawn(.{}, Runner.run, .{&r});
    defer daemon_thread.join();

    var ready = false;
    var tries: usize = 0;
    while (tries < 60) : (tries += 1) {
        if (daemon.sockCall(gpa, io, spath, "{\"op\":\"ping\"}", 2_000, null)) |p_val| {
            var p = p_val;
            p.deinit();
            ready = true;
            break;
        } else |_| {
            io.sleep(.fromMilliseconds(25), .awake) catch {};
        }
    }
    try std.testing.expect(ready);

    // Send 3 concurrent calls — after the 2nd arrives, child crashes with exit 7.
    // All 3 batch workers MUST wake promptly (< 2s, not 10s timeout) with ok=false.
    const batch_input =
        \\{"id":1,"tool":"hang","args":{}}
        \\{"id":2,"tool":"hang","args":{}}
        \\{"id":3,"tool":"hang","args":{}}
        \\
    ;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    const start_ts = Io.Clock.awake.now(io);
    try batch.runBatch(gpa, io, .{ .socket = spath }, batch_input, 3, 10_000, &out);
    const elapsed_ms: i64 = @intCast(@divTrunc(start_ts.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));
    try std.testing.expect(elapsed_ms < 2000);

    var err_lines: usize = 0;
    var it = std.mem.splitScalar(u8, out.items, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var parsed = try json_util.parse(gpa, line);
        defer parsed.deinit();
        try std.testing.expectEqual(false, json_util.getBool(parsed.value, "ok") orelse true);
        err_lines += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), err_lines);
}

test "encodeDaemonError escapes quotes/newlines and cmdMcp add refuses to overwrite corrupt config.json" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. encodeDaemonError properly JSON-escapes control characters and quotes
    {
        const encoded = try daemon.encodeDaemonError(gpa, "bad \"quote\"\nline2");
        defer gpa.free(encoded);
        var parsed = try json_util.parse(gpa, encoded);
        defer parsed.deinit();
        try std.testing.expectEqualStrings("bad \"quote\"\nline2", json_util.getString(parsed.value, "error").?);
    }

    // 2. cmdMcp add refuses to clobber corrupt config.json
    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-corrupt-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_home);
        gpa.free(tmp_home);
    }
    const cfg_path = try store.settingsPath(gpa, tmp_home);
    defer gpa.free(cfg_path);
    try store.writeFileAtomic(gpa, io, cfg_path, "{corrupt json", false);

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("HANDZ_HOME", tmp_home);

    try std.testing.expectEqual(@as(u8, 1), try cli.cmdMcp(gpa, io, &env_map, &.{
        "add", "s1", "--url", "https://example.com/mcp",
    }));

    // Verify original corrupt file was NOT overwritten.
    const still_raw = (try store.loadSettingsRaw(gpa, io, tmp_home)).?;
    defer gpa.free(still_raw);
    try std.testing.expectEqualStrings("{corrupt json", still_raw);

    // 3. cmdMcp list rejects unexpected extra arguments with exit 2.
    try std.testing.expectEqual(@as(u8, 2), try cli.cmdMcp(gpa, io, &env_map, &.{ "list", "--bogus" }));
}

test "HttpTransport rejects CRLF header injection and answers mid-SSE server-initiated ping without deadlock" {
    const build_options = @import("build_options");
    if (comptime !build_options.enable_net) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Unsafe CRLF header value fails closed with error.InvalidHeader.
    {
        var hdrs = try gpa.alloc(KV, 1);
        hdrs[0] = .{
            .key = try gpa.dupe(u8, "X-Test"),
            .value = try gpa.dupe(u8, "good\r\nX-Injected: evil"),
        };
        var spec = ServerSpec{
            .url = try gpa.dupe(u8, "http://127.0.0.1:1/mcp"),
            .headers = hdrs,
        };
        defer spec.deinit(gpa);

        var ht = try transport.HttpTransport.init(gpa, io, &spec, null, 2_000);
        defer ht.deinit();
        try std.testing.expectError(error.InvalidHeader, ht.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", 1));
    }

    // 2. Server sends a server-initiated `ping` over an open POST SSE stream and BLOCKS
    //    sending the `wanted_id` reply until it receives the client's auxiliary POST reply.
    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const MidSsePingSrv = struct {
        alloc: Allocator,
        io: Io,
        srv: *Io.net.Server,
        got_ping_reply: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) !void {
            // Connection 1: original client POST -> respond with SSE stream emitting server-initiated ping.
            const c1 = try ctx.srv.accept(ctx.io);
            defer c1.close(ctx.io);
            var req1 = try TestHttpReq.read(ctx.alloc, ctx.io, c1);
            defer req1.deinit(ctx.alloc);

            const ping_ev = "data: {\"jsonrpc\":\"2.0\",\"id\":999,\"method\":\"ping\"}\n\n";
            var wbuf: [1024]u8 = undefined;
            var sw = c1.writer(ctx.io, &wbuf);
            try sw.interface.writeAll(
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: text/event-stream\r\n" ++
                    "Transfer-Encoding: chunked\r\n" ++
                    "Connection: close\r\n\r\n",
            );
            try sw.interface.print("{x}\r\n{s}\r\n", .{ ping_ev.len, ping_ev });
            try sw.interface.flush();

            // Connection 2: auxiliary POST reply to ping id=999 MUST arrive while c1 is still open.
            const c2 = try ctx.srv.accept(ctx.io);
            defer c2.close(ctx.io);
            var req2 = try TestHttpReq.read(ctx.alloc, ctx.io, c2);
            defer req2.deinit(ctx.alloc);
            if (std.mem.indexOf(u8, req2.body, "\"id\":999") != null and
                std.mem.indexOf(u8, req2.body, "\"result\":{}") != null)
            {
                ctx.got_ping_reply.store(true, .seq_cst);
            }
            try http_server.writeAllStream(ctx.io, c2, "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");

            // Now send the actual wanted_id=7 reply on c1 and finish the stream.
            const reply_ev = "data: {\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"ok\":true}}\n\n";
            try sw.interface.print("{x}\r\n{s}\r\n0\r\n\r\n", .{ reply_ev.len, reply_ev });
            try sw.interface.flush();
        }
    };

    var sctx = MidSsePingSrv{ .alloc = gpa, .io = io, .srv = &listener };
    var fut = try io.concurrent(MidSsePingSrv.run, .{&sctx});

    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/mcp", .{port});
    defer gpa.free(url);
    const spec = ServerSpec{ .url = url };
    var ht = try transport.HttpTransport.init(gpa, io, &spec, null, 5_000);
    defer ht.deinit();

    try ht.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/list\"}", 7);
    try fut.await(io);

    try std.testing.expect(sctx.got_ping_reply.load(.acquire));
    var msg = try ht.receive(gpa);
    defer msg.deinit();
    try std.testing.expectEqual(@as(i64, 7), json_util.getInt(msg.value, "id").?);
}

test "serveDaemon lifetime exclusive lock prevents concurrent second daemon from clobbering live socket" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_home = try std.fmt.allocPrint(gpa, "/tmp/hz-dlock-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_home);
        gpa.free(tmp_home);
    }

    const warm_script =
        \\while IFS= read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18"}}\n' "$id"
        \\      ;;
        \\  esac
        \\done
    ;

    var env_map = try std.testing.environ.createMap(gpa);
    defer env_map.deinit();

    var spec = ServerSpec{
        .command = try gpa.dupe(u8, "/bin/sh"),
        .args = blk: {
            var a = try gpa.alloc([]u8, 2);
            a[0] = try gpa.dupe(u8, "-c");
            a[1] = try gpa.dupe(u8, warm_script);
            break :blk a;
        },
        .persistent = true,
    };
    defer spec.deinit(gpa);

    const spath = try daemon.socketPath(gpa, io, tmp_home, "locktest", &spec, &env_map);
    defer gpa.free(spath);

    const Runner = struct {
        alloc: Allocator,
        io: Io,
        home: []const u8,
        spec: *const ServerSpec,
        env: *const std.process.Environ.Map,
        fn run(self: *@This()) !u8 {
            return daemon.serveDaemon(self.alloc, self.io, self.home, "locktest", self.spec, self.env, 10_000);
        }
    };

    var r1 = Runner{ .alloc = gpa, .io = io, .home = tmp_home, .spec = &spec, .env = &env_map };
    var f1 = try io.concurrent(Runner.run, .{&r1});

    var ready = false;
    var tries: usize = 0;
    while (tries < 60) : (tries += 1) {
        if (daemon.sockCall(gpa, io, spath, "{\"op\":\"ping\"}", 2_000, null)) |p_val| {
            var p = p_val;
            p.deinit();
            ready = true;
            break;
        } else |_| {
            io.sleep(.fromMilliseconds(25), .awake) catch {};
        }
    }
    try std.testing.expect(ready);

    const ino_before = (try Io.Dir.cwd().statFile(io, spath, .{})).inode;

    // Starting a second daemon for the same server must exit 0 immediately without touching the live socket.
    const rc2 = try daemon.serveDaemon(gpa, io, tmp_home, "locktest", &spec, &env_map, 10_000);
    try std.testing.expectEqual(@as(u8, 0), rc2);

    const ino_after = (try Io.Dir.cwd().statFile(io, spath, .{})).inode;
    try std.testing.expectEqual(ino_before, ino_after);

    var stop_resp = try daemon.sockCall(gpa, io, spath, "{\"op\":\"stop\"}", 2_000, null);
    stop_resp.deinit();
    try std.testing.expectEqual(@as(u8, 0), try f1.await(io));
}
