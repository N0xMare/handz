const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;

const store = @import("../store.zig");
const auth = @import("../auth.zig");
const util = @import("util.zig");
const auth_store = @import("store.zig");
const chatgpt = @import("chatgpt.zig");
const grok = @import("grok.zig");
const codex = @import("codex.zig");
const claude = @import("claude.zig");

const AuthStore = auth.AuthStore;
const RESOURCE = auth.RESOURCE;
const SCOPE = auth.SCOPE;
const DYNAMIC_CLIENT_ID = auth.DYNAMIC_CLIENT_ID;
const GROK_ISSUER = auth.GROK_ISSUER;
const GROK_CLIENT_ID = auth.GROK_CLIENT_ID;
const GROK_API_BASE = auth.GROK_API_BASE;
const GROK_PROXY_API_BASE = auth.GROK_PROXY_API_BASE;
const CODEX_API_BASE = auth.CODEX_API_BASE;
const CODEX_CLIENT_ID = auth.CODEX_CLIENT_ID;
const waitForAsyncRefresh = auth.waitForAsyncRefresh;
const isAsyncRefreshInflight = auth.isAsyncRefreshInflight;
const checkIdToken = auth.checkIdToken;
const urlEncode = auth.urlEncode;
const isGrokTerminalRefreshError = auth.isGrokTerminalRefreshError;

fn testTmpHome(allocator: Allocator, io: Io, tag: []const u8) ![]u8 {
    var r: [6]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const path = try std.fmt.allocPrint(allocator, "/tmp/hz-auth-test-{s}-{s}", .{ tag, &hex });
    try store.ensureDir(io, path);
    return path;
}

fn testReadHttpRequest(allocator: Allocator, io: Io, conn: Io.net.Stream) ![]u8 {
    if (comptime !builtin.is_test) @compileError("test-only helper");
    var rbuf: [4096]u8 = undefined;
    var sr = conn.reader(io, &rbuf);
    const r = &sr.interface;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var header_end: ?usize = null;
    var content_len: usize = 0;

    for (0..4096) |_| {
        if (header_end) |he| {
            if (out.items.len >= he + content_len) break;
        }
        if (out.items.len >= 4 * 1024 * 1024) break;
        const avail = r.peekGreedy(1) catch break;
        try out.appendSlice(allocator, avail);
        r.toss(avail.len);

        if (header_end == null) {
            if (std.mem.indexOf(u8, out.items, "\r\n\r\n")) |idx| {
                header_end = idx + 4;
                const head = out.items[0..idx];
                var lines = std.mem.splitSequence(u8, head, "\r\n");
                _ = lines.next();
                while (lines.next()) |line| {
                    if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
                        const hname = std.mem.trim(u8, line[0..colon], " \t");
                        if (std.ascii.eqlIgnoreCase(hname, "content-length")) {
                            const hval = std.mem.trim(u8, line[colon + 1 ..], " \t");
                            content_len = std.fmt.parseInt(usize, hval, 10) catch 0;
                        }
                    }
                }
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

fn testWriteHttpResponse(io: Io, conn: Io.net.Stream, status_line: []const u8, body: []const u8) !void {
    var wbuf: [4096]u8 = undefined;
    var sw = conn.writer(io, &wbuf);
    const w = &sw.interface;
    try w.print(
        "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ status_line, body.len, body },
    );
    try w.flush();
}

fn testMakeJwt(allocator: Allocator, payload_json: []const u8) ![]u8 {
    const hdr = "{\"alg\":\"RS256\",\"typ\":\"JWT\"}";
    const hdr_len = std.base64.url_safe_no_pad.Encoder.calcSize(hdr.len);
    const pay_len = std.base64.url_safe_no_pad.Encoder.calcSize(payload_json.len);
    const hdr_b64 = try allocator.alloc(u8, hdr_len);
    defer allocator.free(hdr_b64);
    const pay_b64 = try allocator.alloc(u8, pay_len);
    defer allocator.free(pay_b64);
    _ = std.base64.url_safe_no_pad.Encoder.encode(hdr_b64, hdr);
    _ = std.base64.url_safe_no_pad.Encoder.encode(pay_b64, payload_json);
    return std.fmt.allocPrint(allocator, "{s}.{s}.fakesig", .{ hdr_b64, pay_b64 });
}

test "hostId persistence, urn:uuid format, and 0600 permissions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "hostid");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const st = AuthStore.init(alloc, io, home, null);
    const id1 = try st.hostId();
    defer alloc.free(id1);

    try std.testing.expect(std.mem.startsWith(u8, id1, "urn:uuid:"));
    try std.testing.expectEqual(@as(usize, "urn:uuid:".len + 36), id1.len);
    const u = id1["urn:uuid:".len..];
    try std.testing.expectEqual(@as(u8, '-'), u[8]);
    try std.testing.expectEqual(@as(u8, '-'), u[13]);
    try std.testing.expectEqual(@as(u8, '-'), u[18]);
    try std.testing.expectEqual(@as(u8, '-'), u[23]);

    const id2 = try st.hostId();
    defer alloc.free(id2);
    try std.testing.expectEqualStrings(id1, id2);

    const hid_path = try std.fmt.allocPrint(alloc, "{s}/host_id", .{home});
    defer alloc.free(hid_path);
    const f = try store.openFileAuto(io, hid_path, .{ .mode = .read_only });
    defer f.close(io);
    const stat = try f.stat(io);
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
}

test "setApiKey, getSavedApiKey, listSavedApiKeyNames, and resolveApiKey env precedence" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "apikeys");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("OPENAI_API_KEY", "env-openai-key");
    try env_map.put("ANTHROPIC_API_KEY", "");

    const st = AuthStore.init(alloc, io, home, &env_map);

    try std.testing.expect((try st.getSavedApiKey("OPENAI_API_KEY")) == null);
    try std.testing.expect(!(try st.setApiKey("NONEXISTENT_KEY", null)));

    try std.testing.expect(try st.setApiKey("OPENAI_API_KEY", "saved-openai-key"));
    try std.testing.expect(try st.setApiKey("ANTHROPIC_API_KEY", "saved-anthropic-key"));
    try std.testing.expect(try st.setApiKey("OPENROUTER_API_KEY", "saved-or-key"));
    try std.testing.expect(try st.setApiKey("GEMINI_API_KEY", "saved-gemini-key"));
    try std.testing.expect(try st.setApiKey("MY_CUSTOM_KEY", "saved-custom-key"));

    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    {
        const f = try store.openFileAuto(io, apath, .{ .mode = .read_only });
        defer f.close(io);
        const stat = try f.stat(io);
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }

    const saved_oai = (try st.getSavedApiKey("OPENAI_API_KEY")).?;
    defer alloc.free(saved_oai);
    try std.testing.expectEqualStrings("saved-openai-key", saved_oai);

    const res_oai = (try st.resolveApiKey("OPENAI_API_KEY")).?;
    defer alloc.free(res_oai);
    try std.testing.expectEqualStrings("env-openai-key", res_oai);

    const res_anth = (try st.resolveApiKey("ANTHROPIC_API_KEY")).?;
    defer alloc.free(res_anth);
    try std.testing.expectEqualStrings("saved-anthropic-key", res_anth);

    const res_custom = (try st.resolveApiKey("MY_CUSTOM_KEY")).?;
    defer alloc.free(res_custom);
    try std.testing.expectEqualStrings("saved-custom-key", res_custom);

    const names = try st.listSavedApiKeyNames();
    defer {
        for (names) |n| alloc.free(n);
        alloc.free(names);
    }
    try std.testing.expectEqual(@as(usize, 5), names.len);
    try std.testing.expectEqualStrings("ANTHROPIC_API_KEY", names[0]);
    try std.testing.expectEqualStrings("GEMINI_API_KEY", names[1]);
    try std.testing.expectEqualStrings("MY_CUSTOM_KEY", names[2]);
    try std.testing.expectEqualStrings("OPENAI_API_KEY", names[3]);
    try std.testing.expectEqualStrings("OPENROUTER_API_KEY", names[4]);

    try std.testing.expect(try st.setApiKey("MY_CUSTOM_KEY", null));
    try std.testing.expect((try st.getSavedApiKey("MY_CUSTOM_KEY")) == null);
    try std.testing.expect((try st.resolveApiKey("MY_CUSTOM_KEY")) == null);
}

test "planSigns and resolveCredentials never leak ChatGPT token to custom api_base" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "plansigns");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("OPENAI_API_KEY", "sk-openai-default");
    try env_map.put("GATEWAY_KEY", "sk-gateway");

    const st = AuthStore.init(alloc, io, home, &env_map);

    try std.testing.expect(!st.hasChatGptLogin());
    try std.testing.expect(!st.planSigns(.openai_responses, .auto, RESOURCE, "OPENAI_API_KEY"));
    try std.testing.expect(st.planSigns(.openai_responses, .chatgpt, RESOURCE, "OPENAI_API_KEY"));
    try std.testing.expect(!st.planSigns(.anthropic, .chatgpt, "https://api.anthropic.com", "ANTHROPIC_API_KEY"));
    try std.testing.expect(!st.planSigns(.openai_chat, .chatgpt, RESOURCE, "OPENAI_API_KEY"));

    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    const future_exp = @as(f64, @floatFromInt(store.nowMs(io))) / 1000.0 + 3600.0;
    const auth_json = try std.fmt.allocPrint(alloc,
        \\{{
        \\ "active": "user-1",
        \\ "accounts": {{
        \\  "user-1": {{
        \\   "subject": "user-1",
        \\   "email": "u@example.com",
        \\   "client_id": "cid-1",
        \\   "access_token": "chatgpt-access-tok",
        \\   "refresh_token": "chatgpt-refresh-tok",
        \\   "expires_at": {d:.1},
        \\   "plan_usage": true
        \\  }}
        \\ }}
        \\}}
        \\
    , .{future_exp});
    defer alloc.free(auth_json);
    try store.writeFileAtomic(alloc, io, apath, auth_json, true);

    try std.testing.expect(st.hasChatGptLogin());

    if (comptime build_options.enable_chatgpt_oauth) {
        try std.testing.expect(st.planSigns(.openai_responses, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY"));
        try std.testing.expect(st.planSigns(.openai_responses, .auto, "https://api.openai.com/v1/", "OPENAI_API_KEY"));

        try std.testing.expect(!st.planSigns(.openai_responses, .auto, "https://my-gateway.local/v1", "OPENAI_API_KEY"));
        try std.testing.expect(!st.planSigns(.openai_responses, .auto, "http://127.0.0.1:8080/v1", "OPENAI_API_KEY"));

        try std.testing.expect(!st.planSigns(.openai_responses, .auto, "https://api.openai.com/v1", "GATEWAY_KEY"));

        try std.testing.expect(st.planSigns(.openai_responses, .auto, "https://api.openai.com/v1", "UNSET_CUSTOM_KEY"));

        try std.testing.expect(!st.planSigns(.anthropic, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY"));
        try std.testing.expect(!st.planSigns(.openai_chat, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY"));

        try std.testing.expect(!st.planSigns(.openai_responses, .api_key, RESOURCE, "OPENAI_API_KEY"));
        try std.testing.expect(!st.planSigns(.openai_responses, .none, RESOURCE, "OPENAI_API_KEY"));

        {
            var c = try st.resolveCredentials(.openai_responses, .auto, RESOURCE, "OPENAI_API_KEY", false);
            defer c.deinit(alloc);
            try std.testing.expect(c.is_chatgpt_plan);
            try std.testing.expectEqualStrings("chatgpt", c.auth_kind);
            try std.testing.expectEqualStrings("chatgpt-access-tok", c.token.?);
        }
    } else {
        try std.testing.expect(!st.planSigns(.openai_responses, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY"));
        {
            var c = try st.resolveCredentials(.openai_responses, .auto, RESOURCE, "OPENAI_API_KEY", false);
            defer c.deinit(alloc);
            try std.testing.expect(!c.is_chatgpt_plan);
            try std.testing.expectEqualStrings("api_key", c.auth_kind);
            try std.testing.expectEqualStrings("sk-openai-default", c.token.?);
        }
        try std.testing.expectError(error.OAuthDisabled, st.resolveCredentials(.openai_responses, .chatgpt, RESOURCE, "OPENAI_API_KEY", false));
        try std.testing.expectError(error.OAuthDisabled, st.loginChatGpt(.{}));
    }
    {
        var c = try st.resolveCredentials(.openai_responses, .auto, "http://127.0.0.1:8080/v1", "OPENAI_API_KEY", false);
        defer c.deinit(alloc);
        try std.testing.expect(!c.is_chatgpt_plan);
        try std.testing.expectEqualStrings("api_key", c.auth_kind);
        try std.testing.expectEqualStrings("sk-openai-default", c.token.?);
    }
    {
        var c = try st.resolveCredentials(.openai_responses, .none, RESOURCE, "OPENAI_API_KEY", false);
        defer c.deinit(alloc);
        try std.testing.expect(!c.is_chatgpt_plan);
        try std.testing.expectEqualStrings("none", c.auth_kind);
        try std.testing.expect(c.token == null);
    }
}

test "accessToken cached hit, expiry refresh, and terminal refresh_token_reused clearing tokens" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "refresh");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/", .{port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_AUTH_BASE", base_url);

    const st = AuthStore.init(alloc, io, home, &env_map);
    const expected_base = base_url[0 .. base_url.len - 1];
    try std.testing.expectEqualStrings(expected_base, st.authBase());

    try std.testing.expectError(error.NeedLogin, st.accessToken(false));

    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    const now_s = @as(f64, @floatFromInt(store.nowMs(io))) / 1000.0;
    {
        const raw = try std.fmt.allocPrint(alloc,
            \\{{
            \\ "active": "sub-1",
            \\ "accounts": {{
            \\  "sub-1": {{
            \\   "subject": "sub-1",
            \\   "email": "dev@example.com",
            \\   "client_id": "issued-cid",
            \\   "access_token": "cached-tok-1",
            \\   "refresh_token": "rt-1",
            \\   "expires_at": {d:.1},
            \\   "scopes": ["openid", "chatgpt.tokens.use.direct"],
            \\   "plan_usage": true
            \\  }}
            \\ }}
            \\}}
            \\
        , .{now_s + 3600.0});
        defer alloc.free(raw);
        try store.writeFileAtomic(alloc, io, apath, raw, true);
    }

    {
        const tok = try st.accessToken(false);
        defer alloc.free(tok);
        try std.testing.expectEqualStrings("cached-tok-1", tok);
    }

    {
        const near_raw = try std.fmt.allocPrint(alloc,
            \\{{
            \\ "active": "sub-1",
            \\ "accounts": {{
            \\  "sub-1": {{
            \\   "subject": "sub-1",
            \\   "email": "dev@example.com",
            \\   "client_id": "issued-cid",
            \\   "access_token": "expiring-tok",
            \\   "refresh_token": "rt-1",
            \\   "expires_at": {d:.1},
            \\   "scopes": ["openid", "chatgpt.tokens.use.direct"],
            \\   "plan_usage": true
            \\  }}
            \\ }}
            \\}}
            \\
        , .{now_s + 30.0});
        defer alloc.free(near_raw);
        try store.writeFileAtomic(alloc, io, apath, near_raw, true);

        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            captured: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.captured = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "200 OK",
                    "{\"access_token\":\"rotated-tok-2\",\"refresh_token\":\"rt-2\",\"expires_in\":3600,\"token_type\":\"Bearer\"}",
                );
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const tok2 = try st.accessToken(false);
        defer alloc.free(tok2);
        try fut.await(io);
        defer if (sctx.captured) |c| alloc.free(c);

        try std.testing.expectEqualStrings("rotated-tok-2", tok2);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "POST /api/accounts/oauth/token HTTP/1.1") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "grant_type=refresh_token") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "client_id=issued-cid") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "refresh_token=rt-1") != null);

        const tok2_cached = try st.accessToken(false);
        defer alloc.free(tok2_cached);
        try std.testing.expectEqualStrings("rotated-tok-2", tok2_cached);
        try std.testing.expect(st.hasChatGptLogin());
    }

    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "500 Internal Server Error",
                    "{\"error\":{\"code\":\"server_error\"}}",
                );
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const res = st.accessToken(true);
        try fut.await(io);
        try std.testing.expectError(error.AuthFailed, res);
        try std.testing.expect(st.hasChatGptLogin());
    }

    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "401 Unauthorized",
                    "{\"error\":{\"code\":\"refresh_token_reused\",\"message\":\"Refresh token was already used\"}}",
                );
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const res = st.accessToken(true);
        try fut.await(io);
        try std.testing.expectError(error.NeedLogin, res);

        try std.testing.expect(!st.hasChatGptLogin());
        var summary = (try st.activeAccountSummary()).?;
        defer summary.deinit(alloc);
        try std.testing.expect(!summary.has_refresh);
        try std.testing.expectEqual(@as(f64, 0.0), summary.expires_at);

        const disk_raw = try store.readFileAllocAuto(alloc, io, apath, 64 * 1024);
        defer alloc.free(disk_raw);
        try std.testing.expect(std.mem.indexOf(u8, disk_raw, "\"client_id\": \"issued-cid\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, disk_raw, "rotated-tok-2") == null);
        try std.testing.expect(std.mem.indexOf(u8, disk_raw, "rt-2") == null);
    }
}

test "checkIdToken valid claims and rejected iss, aud, nonce, expiry, sub" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const now_s: f64 = 1_700_000_000.0;

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":\"cid-1\",\"exp\":1700003600,\"nonce\":\"n-123\",\"sub\":\"usr-42\",\"email\":\"a@b.com\"}",
        );
        defer alloc.free(tok);

        var claims = try checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s);
        defer claims.deinit(alloc);
        try std.testing.expectEqualStrings("usr-42", claims.sub);
        try std.testing.expectEqualStrings("a@b.com", claims.email.?);
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":[\"other\",\"cid-1\"],\"exp\":1699999950,\"nonce\":\"n-123\",\"sub\":\"usr-99\"}",
        );
        defer alloc.free(tok);

        var claims = try checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s);
        defer claims.deinit(alloc);
        try std.testing.expectEqualStrings("usr-99", claims.sub);
        try std.testing.expect(claims.email == null);
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":\"cid-1\",\"exp\":1700003600,\"nonce\":\"wrong\",\"sub\":\"usr-42\"}",
        );
        defer alloc.free(tok);
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s));
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":\"other-cid\",\"exp\":1700003600,\"nonce\":\"n-123\",\"sub\":\"usr-42\"}",
        );
        defer alloc.free(tok);
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s));
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://evil.example.com\",\"aud\":\"cid-1\",\"exp\":1700003600,\"nonce\":\"n-123\",\"sub\":\"usr-42\"}",
        );
        defer alloc.free(tok);
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s));
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":\"cid-1\",\"exp\":1699999900,\"nonce\":\"n-123\",\"sub\":\"usr-42\"}",
        );
        defer alloc.free(tok);
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s));
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":\"cid-1\",\"exp\":1700003600,\"nonce\":\"n-123\"}",
        );
        defer alloc.free(tok);
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s));
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, "not-a-jwt", "https://auth.openai.com", "cid-1", "n-123", now_s));
    }
}

test "logoutChatGpt OIDC discovery, token revocation, and local token clear preserving client_id and host_id" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "logout");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_AUTH_BASE", base_url);

    const st = AuthStore.init(alloc, io, home, &env_map);
    const hid = try st.hostId();
    defer alloc.free(hid);

    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    const auth_json =
        \\{
        \\ "active": "sub-logout",
        \\ "accounts": {
        \\  "sub-logout": {
        \\   "subject": "sub-logout",
        \\   "email": "bye@example.com",
        \\   "client_id": "cid-keep-me",
        \\   "access_token": "tok-to-clear",
        \\   "refresh_token": "rt-to-revoke",
        \\   "id_token": "id-to-clear",
        \\   "expires_at": 1900000000.0,
        \\   "plan_usage": true
        \\  }
        \\ }
        \\}
        \\
    ;
    try store.writeFileAtomic(alloc, io, apath, auth_json, true);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        base_url: []const u8,
        disco_req: ?[]u8 = null,
        revoke_req: ?[]u8 = null,

        fn run(ctx: *@This()) !void {
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.disco_req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                const body = try std.fmt.allocPrint(
                    ctx.alloc,
                    "{{\"revocation_endpoint\":\"{s}/oauth/revoke\"}}",
                    .{ctx.base_url},
                );
                defer ctx.alloc.free(body);
                try testWriteHttpResponse(ctx.io, conn, "200 OK", body);
            }
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.revoke_req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                try testWriteHttpResponse(ctx.io, conn, "200 OK", "{}");
            }
        }
    };

    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .base_url = base_url };
    var fut = try io.concurrent(SrvCtx.run, .{&sctx});

    const revoked = try st.logoutChatGpt();
    try fut.await(io);
    defer if (sctx.disco_req) |d| alloc.free(d);
    defer if (sctx.revoke_req) |r| alloc.free(r);

    try std.testing.expect(revoked);
    try std.testing.expect(std.mem.indexOf(u8, sctx.disco_req.?, "GET /.well-known/openid-configuration HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, sctx.revoke_req.?, "POST /oauth/revoke HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, sctx.revoke_req.?, "token=rt-to-revoke") != null);
    try std.testing.expect(std.mem.indexOf(u8, sctx.revoke_req.?, "token_type_hint=refresh_token") != null);
    try std.testing.expect(std.mem.indexOf(u8, sctx.revoke_req.?, "client_id=cid-keep-me") != null);

    try std.testing.expect(!st.hasChatGptLogin());
    const hid_after = try st.hostId();
    defer alloc.free(hid_after);
    try std.testing.expectEqualStrings(hid, hid_after);

    const disk_raw = try store.readFileAllocAuto(alloc, io, apath, 64 * 1024);
    defer alloc.free(disk_raw);
    try std.testing.expect(std.mem.indexOf(u8, disk_raw, "\"client_id\": \"cid-keep-me\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, disk_raw, "tok-to-clear") == null);
    try std.testing.expect(std.mem.indexOf(u8, disk_raw, "rt-to-revoke") == null);
    try std.testing.expect(std.mem.indexOf(u8, disk_raw, "id-to-clear") == null);
}

test "loginChatGpt end-to-end paste-URL PKCE callback, code exchange, and JWT verification" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "login");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var oauth_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer oauth_srv.deinit(io);
    const oauth_port = oauth_srv.socket.address.getPort();

    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{oauth_port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_AUTH_BASE", base_url);

    const st = AuthStore.init(alloc, io, home, &env_map);

    const cb_path = try std.fmt.allocPrint(alloc, "{s}/callback_url.txt", .{home});
    defer alloc.free(cb_path);
    const write_f = try store.createFileAuto(io, cb_path, .{ .truncate = true, .read = false });
    defer write_f.close(io);
    const read_f = try store.openFileAuto(io, cb_path, .{ .mode = .read_only });
    defer read_f.close(io);

    const PromptBridge = struct {
        alloc: Allocator,
        io: Io,
        write_f: Io.File,
        prompt_msg: ?[]u8 = null,
        redirect_uri_out: ?[]u8 = null,
        nonce_out: ?[]u8 = null,
        challenge_out: ?[]u8 = null,
        wrote_callback: bool = false,

        fn deinit(self: *@This()) void {
            if (self.prompt_msg) |m| self.alloc.free(m);
            if (self.redirect_uri_out) |r| self.alloc.free(r);
            if (self.nonce_out) |n| self.alloc.free(n);
            if (self.challenge_out) |c| self.alloc.free(c);
        }

        fn onNotify(ctx_ptr: ?*anyopaque, msg: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
            self.prompt_msg = self.alloc.dupe(u8, msg) catch return;
            const start = std.mem.indexOf(u8, msg, "http://") orelse return;
            const rest = msg[start..];
            const end = std.mem.indexOfAny(u8, rest, " \t\r\n") orelse rest.len;
            const url = rest[0..end];
            const q_idx = std.mem.indexOfScalar(u8, url, '?') orelse return;
            const qs = url[q_idx + 1 ..];

            var state_opt: ?[]u8 = null;
            defer if (state_opt) |s| self.alloc.free(s);

            var it = std.mem.splitScalar(u8, qs, '&');
            while (it.next()) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                const k = util.urlDecode(self.alloc, pair[0..eq]) catch return;
                defer self.alloc.free(k);
                const v = util.urlDecode(self.alloc, pair[eq + 1 ..]) catch return;
                if (std.mem.eql(u8, k, "redirect_uri") and self.redirect_uri_out == null) {
                    self.redirect_uri_out = v;
                } else if (std.mem.eql(u8, k, "state") and state_opt == null) {
                    state_opt = v;
                } else if (std.mem.eql(u8, k, "nonce") and self.nonce_out == null) {
                    self.nonce_out = v;
                } else if (std.mem.eql(u8, k, "code_challenge") and self.challenge_out == null) {
                    self.challenge_out = v;
                } else {
                    self.alloc.free(v);
                }
            }

            const redir = self.redirect_uri_out orelse return;
            const state = state_opt orelse return;
            const pasted = std.fmt.allocPrint(
                self.alloc,
                "{s}?code=auth-code-xyz&state={s}&client_id=cid-issued\r\n",
                .{ redir, state },
            ) catch return;
            defer self.alloc.free(pasted);

            var wbuf: [512]u8 = undefined;
            var fw: Io.File.Writer = .initStreaming(self.write_f, self.io, &wbuf);
            fw.interface.writeAll(pasted) catch return;
            fw.interface.flush() catch return;
            self.wrote_callback = true;
        }
    };

    var bridge = PromptBridge{ .alloc = alloc, .io = io, .write_f = write_f };
    defer bridge.deinit();

    const TokenSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        base_url: []const u8,
        bridge: *PromptBridge,
        captured: ?[]u8 = null,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            ctx.captured = try testReadHttpRequest(ctx.alloc, ctx.io, conn);

            const now_i: i64 = @divFloor(store.nowMs(ctx.io), 1000) + 3600;
            const payload = try std.fmt.allocPrint(
                ctx.alloc,
                "{{\"iss\":\"{s}\",\"aud\":\"cid-issued\",\"exp\":{d},\"nonce\":\"{s}\",\"sub\":\"user-e2e\",\"email\":\"e2e@example.com\"}}",
                .{ ctx.base_url, now_i, ctx.bridge.nonce_out.? },
            );
            defer ctx.alloc.free(payload);
            const id_tok = try testMakeJwt(ctx.alloc, payload);
            defer ctx.alloc.free(id_tok);

            const body = try std.fmt.allocPrint(
                ctx.alloc,
                "{{\"access_token\":\"at-e2e\",\"refresh_token\":\"rt-e2e\",\"expires_in\":3600,\"scope\":\"{s}\",\"id_token\":\"{s}\"}}",
                .{ SCOPE, id_tok },
            );
            defer ctx.alloc.free(body);
            try testWriteHttpResponse(ctx.io, conn, "200 OK", body);
        }
    };

    var token_srv = TokenSrv{ .srv = &oauth_srv, .io = io, .alloc = alloc, .base_url = base_url, .bridge = &bridge };
    defer if (token_srv.captured) |c| alloc.free(c);

    var token_fut = try io.concurrent(TokenSrv.run, .{&token_srv});

    var res = try st.loginChatGpt(.{
        .in_file = read_f,
        .notify_ctx = @ptrCast(&bridge),
        .notify_fn = PromptBridge.onNotify,
    });
    defer res.deinit(alloc);

    try token_fut.await(io);

    try std.testing.expect(bridge.wrote_callback);
    try std.testing.expectEqualStrings("http://127.0.0.1:1455/auth/callback", bridge.redirect_uri_out.?);
    try std.testing.expect(std.mem.indexOf(u8, bridge.prompt_msg.?, "Open this URL in any browser to sign in with ChatGPT:") != null);
    try std.testing.expect(std.mem.indexOf(u8, bridge.prompt_msg.?, "http://127.0.0.1:1455/auth/callback?...") != null);
    try std.testing.expect(std.mem.indexOf(u8, bridge.prompt_msg.?, "Paste the full redirected URL here:") != null);

    try std.testing.expectEqualStrings("user-e2e", res.subject);
    try std.testing.expectEqualStrings("e2e@example.com", res.email.?);
    try std.testing.expect(res.plan_usage);
    try std.testing.expect(res.first_sign_in);
    try std.testing.expect(st.hasChatGptLogin());

    const cap = token_srv.captured.?;
    const body_start = (std.mem.indexOf(u8, cap, "\r\n\r\n") orelse unreachable) + 4;
    const form_body = cap[body_start..];
    var verifier_opt: ?[]u8 = null;
    defer if (verifier_opt) |v| alloc.free(v);
    var fit = std.mem.splitScalar(u8, form_body, '&');
    while (fit.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], "code_verifier")) {
            verifier_opt = try util.urlDecode(alloc, pair[eq + 1 ..]);
        }
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier_opt.?, &digest, .{});
    var chal_buf: [std.base64.url_safe_no_pad.Encoder.calcSize(32)]u8 = undefined;
    const expected_chal = std.base64.url_safe_no_pad.Encoder.encode(&chal_buf, &digest);
    try std.testing.expectEqualStrings(bridge.challenge_out.?, expected_chal);
    try std.testing.expect(std.mem.indexOf(u8, form_body, "redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback") != null);

    // Empty / EOF input and oversized lines (> MAX_CALLBACK_LINE_BYTES) fail cleanly with AuthFailed.
    {
        const NoopNotify = struct {
            fn cb(_: ?*anyopaque, _: []const u8) void {}
        };
        const empty_path = try std.fmt.allocPrint(alloc, "{s}/empty.txt", .{home});
        defer alloc.free(empty_path);
        const ef = try store.createFileAuto(io, empty_path, .{ .truncate = true, .read = true });
        defer ef.close(io);
        try std.testing.expectError(error.AuthFailed, st.loginChatGpt(.{
            .in_file = ef,
            .notify_fn = NoopNotify.cb,
        }));

        const over_path = try std.fmt.allocPrint(alloc, "{s}/oversized.txt", .{home});
        defer alloc.free(over_path);
        const over_buf = try alloc.alloc(u8, util.MAX_CALLBACK_LINE_BYTES + 16);
        defer alloc.free(over_buf);
        @memset(over_buf, 'a');
        try store.writeFileAtomicOpts(alloc, io, over_path, over_buf, false, false);
        const of = try store.openFileAuto(io, over_path, .{ .mode = .read_only });
        defer of.close(io);
        try std.testing.expectError(error.AuthFailed, st.loginChatGpt(.{
            .in_file = of,
            .notify_fn = NoopNotify.cb,
        }));
    }
}

test "urlEncode and parseCallbackUrl handle full URLs, quotes, fragments, reauth, and rejections" {
    const alloc = std.testing.allocator;

    const enc = try urlEncode(alloc, "https://api.openai.com/v1 a+b~c_d-e.f");
    defer alloc.free(enc);
    try std.testing.expectEqualStrings("https%3A%2F%2Fapi.openai.com%2Fv1%20a%2Bb~c_d-e.f", enc);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();

    const fresh_flow: chatgpt.PreparedAuthFlow = .{
        .reauth = false,
        .client_id = DYNAMIC_CLIENT_ID,
        .existing_subject = null,
        .verifier = "v",
        .state = "st-expected-123",
        .nonce = "n",
        .redirect_uri = "http://127.0.0.1:1455/auth/callback",
        .auth_url = "https://auth.openai.com/api/accounts/authorize?...",
    };

    const reauth_flow: chatgpt.PreparedAuthFlow = .{
        .reauth = true,
        .client_id = "cid-existing",
        .existing_subject = "sub-1",
        .verifier = "v",
        .state = "st-expected-123",
        .nonce = "n",
        .redirect_uri = "http://127.0.0.1:1455/auth/callback",
        .auth_url = "https://auth.openai.com/api/accounts/authorize?...",
    };

    {
        const cb = try chatgpt.parseCallbackUrl(
            aa,
            "http://127.0.0.1:1455/auth/callback?code=code-1&state=st-expected-123&client_id=cid-issued",
            fresh_flow,
        );
        try std.testing.expectEqualStrings("code-1", cb.auth_code);
        try std.testing.expectEqualStrings("cid-issued", cb.issued_client_id);
    }

    {
        const cb_sq = try chatgpt.parseCallbackUrl(
            aa,
            "  'http://127.0.0.1:1455/auth/callback?code=code-sq&state=st-expected-123&client_id=cid-sq' \r\n",
            fresh_flow,
        );
        try std.testing.expectEqualStrings("code-sq", cb_sq.auth_code);
        try std.testing.expectEqualStrings("cid-sq", cb_sq.issued_client_id);

        const cb_dq = try chatgpt.parseCallbackUrl(
            aa,
            "\"http://127.0.0.1:1455/auth/callback?code=code-dq&state=st-expected-123&client_id=cid-dq\"",
            fresh_flow,
        );
        try std.testing.expectEqualStrings("code-dq", cb_dq.auth_code);
        try std.testing.expectEqualStrings("cid-dq", cb_dq.issued_client_id);
    }

    {
        const cb = try chatgpt.parseCallbackUrl(
            aa,
            "http://127.0.0.1:1455/auth/callback?code=a%2Bb%2Fc%3D&state=st-expected-123&client_id=cid-frag#done=1",
            fresh_flow,
        );
        try std.testing.expectEqualStrings("a+b/c=", cb.auth_code);
        try std.testing.expectEqualStrings("cid-frag", cb.issued_client_id);
    }

    {
        const cb = try chatgpt.parseCallbackUrl(
            aa,
            "state=st-expected-123&code=code-bare&client_id=cid-bare#frag",
            fresh_flow,
        );
        try std.testing.expectEqualStrings("code-bare", cb.auth_code);
        try std.testing.expectEqualStrings("cid-bare", cb.issued_client_id);
    }

    try std.testing.expectError(
        error.AuthFailed,
        chatgpt.parseCallbackUrl(aa, "http://127.0.0.1:1455/auth/callback?code=c&state=wrong-state&client_id=cid-1", fresh_flow),
    );
    try std.testing.expectError(
        error.AuthFailed,
        chatgpt.parseCallbackUrl(aa, "http://127.0.0.1:1455/auth/callback?code=c&client_id=cid-1", fresh_flow),
    );
    try std.testing.expectError(
        error.AuthFailed,
        chatgpt.parseCallbackUrl(aa, "http://127.0.0.1:1455/auth/callback?error=access_denied&code=c&state=st-expected-123&client_id=cid-1", fresh_flow),
    );
    try std.testing.expectError(
        error.AuthFailed,
        chatgpt.parseCallbackUrl(aa, "http://127.0.0.1:1455/auth/callback?state=st-expected-123&client_id=cid-1", fresh_flow),
    );
    try std.testing.expectError(
        error.AuthFailed,
        chatgpt.parseCallbackUrl(aa, "http://127.0.0.1:1455/auth/callback?code=&state=st-expected-123&client_id=cid-1", fresh_flow),
    );
    try std.testing.expectError(
        error.AuthFailed,
        chatgpt.parseCallbackUrl(aa, "http://127.0.0.1:1455/auth/callback?code=c&state=st-expected-123", fresh_flow),
    );
    try std.testing.expectError(
        error.AuthFailed,
        chatgpt.parseCallbackUrl(aa, "http://127.0.0.1:1455/auth/callback?code=c&state=st-expected-123&client_id=" ++ DYNAMIC_CLIENT_ID, fresh_flow),
    );
    try std.testing.expectError(error.AuthFailed, chatgpt.parseCallbackUrl(aa, "", fresh_flow));
    try std.testing.expectError(error.AuthFailed, chatgpt.parseCallbackUrl(aa, "   \r\n", fresh_flow));
    try std.testing.expectError(error.AuthFailed, chatgpt.parseCallbackUrl(aa, "\"\"", fresh_flow));
    try std.testing.expectError(error.AuthFailed, chatgpt.parseCallbackUrl(aa, "http://127.0.0.1:1455/auth/callback", fresh_flow));

    {
        const cb_omit = try chatgpt.parseCallbackUrl(
            aa,
            "http://127.0.0.1:1455/auth/callback?code=code-reauth&state=st-expected-123",
            reauth_flow,
        );
        try std.testing.expectEqualStrings("code-reauth", cb_omit.auth_code);
        try std.testing.expectEqualStrings("cid-existing", cb_omit.issued_client_id);

        const cb_same = try chatgpt.parseCallbackUrl(
            aa,
            "http://127.0.0.1:1455/auth/callback?code=code-reauth-2&state=st-expected-123&client_id=cid-existing",
            reauth_flow,
        );
        try std.testing.expectEqualStrings("code-reauth-2", cb_same.auth_code);
        try std.testing.expectEqualStrings("cid-existing", cb_same.issued_client_id);

        try std.testing.expectError(
            error.AuthFailed,
            chatgpt.parseCallbackUrl(aa, "http://127.0.0.1:1455/auth/callback?code=code-reauth-3&state=st-expected-123&client_id=cid-other", reauth_flow),
        );
    }
}

test "two-tier async OAuth refresh returns immediately for 180s TTL and updates auth.json in background" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const chatgpt_state = auth_store.asyncRefreshState(.chatgpt);
    waitForAsyncRefresh();
    chatgpt_state.last_fail_s.store(0, .release);
    chatgpt_state.last_success_s.store(0, .release);

    const home = try testTmpHome(alloc, io, "async-refresh");
    defer {
        waitForAsyncRefresh();
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_AUTH_BASE", base_url);

    const st = AuthStore.init(alloc, io, home, &env_map);
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);

    const now_s = @as(f64, @floatFromInt(store.nowMs(io))) / 1000.0;
    const seed_raw = try std.fmt.allocPrint(alloc,
        \\{{
        \\ "active": "sub-async",
        \\ "accounts": {{
        \\  "sub-async": {{
        \\   "subject": "sub-async",
        \\   "email": "async@example.com",
        \\   "client_id": "cid-async",
        \\   "access_token": "existing-valid-tok",
        \\   "refresh_token": "rt-async-1",
        \\   "expires_at": {d:.1},
        \\   "scopes": ["openid", "chatgpt.tokens.use.direct"],
        \\   "plan_usage": true
        \\  }}
        \\ }}
        \\}}
        \\
    , .{now_s + 180.0});
    defer alloc.free(seed_raw);
    try store.writeFileAtomic(alloc, io, apath, seed_raw, true);

    var server_responded = std.atomic.Value(bool).init(false);
    const SlowFakeAuth = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        responded: *std.atomic.Value(bool),

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
            defer ctx.alloc.free(req);
            ctx.io.sleep(.fromMilliseconds(100), .awake) catch {};
            try testWriteHttpResponse(
                ctx.io,
                conn,
                "200 OK",
                "{\"access_token\":\"async-rotated-tok\",\"refresh_token\":\"rt-async-2\",\"expires_in\":3600,\"token_type\":\"Bearer\"}",
            );
            ctx.responded.store(true, .release);
        }
    };

    var sctx = SlowFakeAuth{
        .srv = &server,
        .io = io,
        .alloc = alloc,
        .responded = &server_responded,
    };
    var fut = try io.concurrent(SlowFakeAuth.run, .{&sctx});

    const t0 = Io.Clock.awake.now(io);
    const tok1 = try st.accessToken(false);
    defer alloc.free(tok1);
    const elapsed_ms = t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds();

    try std.testing.expectEqualStrings("existing-valid-tok", tok1);
    try std.testing.expect(elapsed_ms < 80);
    try std.testing.expect(!server_responded.load(.acquire));

    const tok1_dup = try st.accessToken(false);
    defer alloc.free(tok1_dup);
    try std.testing.expectEqualStrings("existing-valid-tok", tok1_dup);

    waitForAsyncRefresh();
    try fut.await(io);
    try std.testing.expect(server_responded.load(.acquire));
    try std.testing.expect(!isAsyncRefreshInflight());

    const tok2 = try st.accessToken(false);
    defer alloc.free(tok2);
    try std.testing.expectEqualStrings("async-rotated-tok", tok2);
    try std.testing.expect(!isAsyncRefreshInflight());

    {
        const fail_home = try testTmpHome(alloc, io, "async-cooldown");
        defer {
            waitForAsyncRefresh();
            chatgpt_state.last_fail_s.store(0, .release);
            store.deleteTreeAuto(io, fail_home);
            alloc.free(fail_home);
        }
        var fail_env = std.process.Environ.Map.init(alloc);
        defer fail_env.deinit();
        var dead_srv = try listen_addr.listen(io, .{ .reuse_address = true });
        const dead_port = dead_srv.socket.address.getPort();
        dead_srv.deinit(io);
        const dead_base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{dead_port});
        defer alloc.free(dead_base);
        try fail_env.put("HANDZ_AUTH_BASE", dead_base);
        try fail_env.put("SSL_CERT_FILE", "/tmp/nonexistent-ca.pem");
        try fail_env.put("SSL_CERT_DIR", "/tmp");

        const fst = AuthStore.init(alloc, io, fail_home, &fail_env);
        const fpath = try fst.authPath(alloc);
        defer alloc.free(fpath);
        try store.writeFileAtomic(alloc, io, fpath, seed_raw, true);

        const ft1 = try fst.accessToken(false);
        defer alloc.free(ft1);
        try std.testing.expectEqualStrings("existing-valid-tok", ft1);
        waitForAsyncRefresh();
        try std.testing.expect(chatgpt_state.last_fail_s.load(.acquire) > 0);

        const ft2 = try fst.accessToken(false);
        defer alloc.free(ft2);
        try std.testing.expectEqualStrings("existing-valid-tok", ft2);
        try std.testing.expect(!isAsyncRefreshInflight());
    }
}

test "isValidRevocationEndpoint validates issuer origin and scheme" {
    if (comptime !build_options.enable_chatgpt_oauth) return;

    try std.testing.expect(util.isValidRevocationEndpoint("https://auth.openai.com", "https://auth.openai.com/oauth/revoke"));
    try std.testing.expect(!util.isValidRevocationEndpoint("https://auth.openai.com", "http://auth.openai.com/oauth/revoke"));
    try std.testing.expect(!util.isValidRevocationEndpoint("https://auth.openai.com", "https://evil.example.com/oauth/revoke"));
    try std.testing.expect(!util.isValidRevocationEndpoint("https://auth.openai.com", "https://auth.openai.com:8443/oauth/revoke"));
    try std.testing.expect(util.isValidRevocationEndpoint("http://127.0.0.1:9999", "http://127.0.0.1:9999/oauth/revoke"));
    try std.testing.expect(!util.isValidRevocationEndpoint("http://127.0.0.1:9999", "http://127.0.0.1:8888/oauth/revoke"));
}

test "logoutChatGpt propagates unreadable and corrupt auth.json errors truthfully" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "logout-err");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const st = AuthStore.init(alloc, io, home, null);

    try std.testing.expect(try st.logoutChatGpt());

    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    try store.writeFileAtomic(alloc, io, apath, "{corrupt json", true);
    try std.testing.expect(std.meta.isError(st.logoutChatGpt()));

    store.deleteFileAuto(io, apath);
    try store.ensureDir(io, apath);
    try std.testing.expectError(error.IsDir, st.logoutChatGpt());
}

test "refreshLocked returns in-memory rotated token when saveAuthObj fails after token rotation" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    if (comptime builtin.link_libc) {
        if (std.c.geteuid() == 0) return;
    }
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "save-fail-tok");
    defer {
        Io.Dir.cwd().setFilePermissions(io, home, Io.File.Permissions.fromMode(0o700), .{}) catch {};
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_AUTH_BASE", base_url);

    const st = AuthStore.init(alloc, io, home, &env_map);
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);

    const now_s = @as(f64, @floatFromInt(store.nowMs(io))) / 1000.0;
    const seed_raw = try std.fmt.allocPrint(alloc,
        \\{{
        \\ "active": "sub-savefail",
        \\ "accounts": {{
        \\  "sub-savefail": {{
        \\   "subject": "sub-savefail",
        \\   "email": "sf@example.com",
        \\   "client_id": "cid-sf",
        \\   "access_token": "old-tok",
        \\   "refresh_token": "rt-old",
        \\   "expires_at": {d:.1},
        \\   "scopes": ["openid", "chatgpt.tokens.use.direct"],
        \\   "plan_usage": true
        \\  }}
        \\ }}
        \\}}
        \\
    , .{now_s + 10.0});
    defer alloc.free(seed_raw);
    try store.writeFileAtomic(alloc, io, apath, seed_raw, true);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        home_dir: []const u8,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
            ctx.alloc.free(req);
            try Io.Dir.cwd().setFilePermissions(ctx.io, ctx.home_dir, Io.File.Permissions.fromMode(0o500), .{});
            try testWriteHttpResponse(
                ctx.io,
                conn,
                "200 OK",
                "{\"access_token\":\"inmem-rotated-tok\",\"refresh_token\":\"rt-new\",\"expires_in\":3600,\"token_type\":\"Bearer\"}",
            );
        }
    };

    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .home_dir = home };
    var fut = try io.concurrent(SrvCtx.run, .{&sctx});

    const tok = try st.accessToken(false);
    defer alloc.free(tok);
    try fut.await(io);

    Io.Dir.cwd().setFilePermissions(io, home, Io.File.Permissions.fromMode(0o700), .{}) catch {};
    try std.testing.expectEqualStrings("inmem-rotated-tok", tok);
}

test "loginGrokDeviceCode handles pending, slow_down, JWT email, expired_token, and access_denied" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "grok-device");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    if (comptime !build_options.enable_grok_oauth) {
        const st = AuthStore.init(alloc, io, home, null);
        try std.testing.expectError(error.OAuthDisabled, st.loginGrokDeviceCode(true));
        return;
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const issuer_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/", .{port});
    defer alloc.free(issuer_url);
    const expected_issuer = issuer_url[0 .. issuer_url.len - 1];

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_GROK_AUTH_ISSUER", issuer_url);
    try env_map.put("HANDZ_GROK_POLL_MS", "2");
    try env_map.put("HANDZ_GROK_CLIENT_VERSION", "1.9.9");

    const st = AuthStore.init(alloc, io, home, &env_map);
    try std.testing.expectEqualStrings(expected_issuer, st.grokIssuer());
    try std.testing.expect(try st.setApiKey("OPENAI_API_KEY", "sk-keep-me"));

    // 1. Happy path: device code -> authorization_pending -> slow_down -> 200 OK with JWT email.
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            device_req: ?[]u8 = null,
            poll_reqs: [3]?[]u8 = @splat(null),

            fn deinit(ctx: *@This()) void {
                if (ctx.device_req) |r| ctx.alloc.free(r);
                for (ctx.poll_reqs) |p| if (p) |r| ctx.alloc.free(r);
            }

            fn run(ctx: *@This()) !void {
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.device_req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    try testWriteHttpResponse(
                        ctx.io,
                        conn,
                        "200 OK",
                        "{\"device_code\":\"dev-123\",\"user_code\":\"ABCD-EFGH\",\"verification_uri\":\"https://auth.x.ai/activate\",\"verification_uri_complete\":\"https://auth.x.ai/activate?user_code=ABCD-EFGH\",\"expires_in\":600,\"interval\":5}",
                    );
                }
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.poll_reqs[0] = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", "{\"error\":\"authorization_pending\"}");
                }
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.poll_reqs[1] = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", "{\"error\":\"slow_down\"}");
                }
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.poll_reqs[2] = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    const id_tok = try testMakeJwt(ctx.alloc, "{\"sub\":\"grok-u1\",\"email\":\"grok@example.com\"}");
                    defer ctx.alloc.free(id_tok);
                    const body = try std.fmt.allocPrint(
                        ctx.alloc,
                        "{{\"access_token\":\"grok-at-1\",\"refresh_token\":\"grok-rt-1\",\"expires_in\":3600,\"id_token\":\"{s}\"}}",
                        .{id_tok},
                    );
                    defer ctx.alloc.free(body);
                    try testWriteHttpResponse(ctx.io, conn, "200 OK", body);
                }
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        defer sctx.deinit();
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        var res = try st.loginGrokDeviceCode(true);
        defer res.deinit(alloc);
        try fut.await(io);

        try std.testing.expectEqualStrings("grok@example.com", res.email.?);
        try std.testing.expectEqualStrings(expected_issuer, res.issuer);
        try std.testing.expect(res.expires_at > @as(f64, @floatFromInt(store.nowMs(io))) / 1000.0);
        try std.testing.expect(st.hasGrokLogin());

        try std.testing.expect(std.mem.indexOf(u8, sctx.device_req.?, "POST /oauth2/device/code HTTP/1.1") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.device_req.?, "client_id=" ++ GROK_CLIENT_ID) != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.device_req.?, "x-grok-client-version: 1.9.9") != null);
        for (sctx.poll_reqs) |p| {
            try std.testing.expect(std.mem.indexOf(u8, p.?, "POST /oauth2/token HTTP/1.1") != null);
            try std.testing.expect(std.mem.indexOf(u8, p.?, "device_code=dev-123") != null);
            try std.testing.expect(std.mem.indexOf(u8, p.?, "client_id=" ++ GROK_CLIENT_ID) != null);
        }

        var status = (try st.grokStatus()).?;
        defer status.deinit(alloc);
        try std.testing.expectEqualStrings("grok@example.com", status.email.?);
        try std.testing.expectEqualStrings(expected_issuer, status.issuer);
        try std.testing.expect(!status.expired);
        try std.testing.expect(status.has_refresh);

        const apath = try st.authPath(alloc);
        defer alloc.free(apath);
        {
            const f = try store.openFileAuto(io, apath, .{ .mode = .read_only });
            defer f.close(io);
            const stat = try f.stat(io);
            try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
        }
        const saved_key = (try st.getSavedApiKey("OPENAI_API_KEY")).?;
        defer alloc.free(saved_key);
        try std.testing.expectEqualStrings("sk-keep-me", saved_key);
    }

    // 2. expired_token -> DeviceCodeExpired, access_denied -> LoginDenied.
    inline for (.{
        .{ "expired_token", error.DeviceCodeExpired },
        .{ "access_denied", error.LoginDenied },
    }) |case| {
        const SrvErr = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            err_code: []const u8,

            fn run(ctx: *@This()) !void {
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    ctx.alloc.free(req);
                    try testWriteHttpResponse(
                        ctx.io,
                        conn,
                        "200 OK",
                        "{\"device_code\":\"dev-err\",\"user_code\":\"WXYZ-1234\",\"verification_uri\":\"https://auth.x.ai/activate\",\"expires_in\":600,\"interval\":1}",
                    );
                }
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    ctx.alloc.free(req);
                    const body = try std.fmt.allocPrint(ctx.alloc, "{{\"error\":\"{s}\"}}", .{ctx.err_code});
                    defer ctx.alloc.free(body);
                    try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", body);
                }
            }
        };
        var sctx = SrvErr{ .srv = &server, .io = io, .alloc = alloc, .err_code = case[0] };
        var fut = try io.concurrent(SrvErr.run, .{&sctx});
        const res = st.loginGrokDeviceCode(true);
        try fut.await(io);
        try std.testing.expectError(case[1], res);
    }
}

test "grokAccessToken refresh, rotation recovery, terminal invalid_grant clearing, async refresh, and logoutGrok" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "grok-refresh");
    defer {
        waitForAsyncRefresh();
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    // Truthful logoutGrok behavior even when OAuth is compiled out.
    {
        const st_plain = AuthStore.init(alloc, io, home, null);
        try std.testing.expect(!(try st_plain.logoutGrok()));

        const apath = try st_plain.authPath(alloc);
        defer alloc.free(apath);
        try store.writeFileAtomic(alloc, io, apath, "{corrupt json", true);
        try std.testing.expect(std.meta.isError(st_plain.logoutGrok()));

        store.deleteFileAuto(io, apath);
        try store.ensureDir(io, apath);
        try std.testing.expectError(error.IsDir, st_plain.logoutGrok());
        store.deleteTreeAuto(io, apath);
    }

    if (comptime !build_options.enable_grok_oauth) {
        const st_off = AuthStore.init(alloc, io, home, null);
        try std.testing.expectError(error.OAuthDisabled, st_off.grokAccessToken(false));
        return;
    }

    const grok_state = auth_store.asyncRefreshState(.grok);
    waitForAsyncRefresh();
    grok_state.last_fail_s.store(0, .release);
    grok_state.last_success_s.store(0, .release);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const issuer_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(issuer_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_GROK_AUTH_ISSUER", issuer_url);

    const st = AuthStore.init(alloc, io, home, &env_map);
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);

    try std.testing.expectError(error.NeedLogin, st.grokAccessToken(false));

    const now_s: i64 = @divFloor(store.nowMs(io), 1000);
    const writeGrokSeed = struct {
        fn call(a: Allocator, io_in: Io, path: []const u8, at: []const u8, rt: []const u8, exp: i64, iss: []const u8) !void {
            const raw = try std.fmt.allocPrint(a,
                \\{{
                \\ "active": null,
                \\ "accounts": {{}},
                \\ "api_keys": {{ "XAI_API_KEY": "xai-saved-key" }},
                \\ "grok": {{
                \\  "access_token": "{s}",
                \\  "refresh_token": "{s}",
                \\  "expires_at": {d},
                \\  "email": "grok@example.com",
                \\  "issuer": "{s}",
                \\  "client_id": "{s}"
                \\ }}
                \\}}
                \\
            , .{ at, rt, exp, iss, GROK_CLIENT_ID });
            defer a.free(raw);
            try store.writeFileAtomic(a, io_in, path, raw, true);
        }
    }.call;

    try writeGrokSeed(alloc, io, apath, "grok-cached-1", "grok-rt-1", now_s + 3600, issuer_url);
    {
        const tok = try st.grokAccessToken(false);
        defer alloc.free(tok);
        try std.testing.expectEqualStrings("grok-cached-1", tok);
        try std.testing.expect(!isAsyncRefreshInflight());
    }

    try writeGrokSeed(alloc, io, apath, "grok-old", "grok-rt-1", now_s + 20, issuer_url);
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            captured: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.captured = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "200 OK",
                    "{\"access_token\":\"grok-rot-2\",\"refresh_token\":\"grok-rt-2\",\"expires_in\":3600}",
                );
            }
        };
        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const tok = try st.grokAccessToken(false);
        defer alloc.free(tok);
        try fut.await(io);
        defer if (sctx.captured) |c| alloc.free(c);

        try std.testing.expectEqualStrings("grok-rot-2", tok);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "POST /oauth2/token HTTP/1.1") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "grant_type=refresh_token") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "refresh_token=grok-rt-1") != null);
    }

    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            apath: []const u8,
            now_s: i64,
            iss: []const u8,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                try writeGrokSeed(ctx.alloc, ctx.io, ctx.apath, "grok-disk-rotated", "grok-rt-3", ctx.now_s + 3600, ctx.iss);
                try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", "{\"error\":\"invalid_grant\"}");
            }
        };
        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .apath = apath, .now_s = now_s, .iss = issuer_url };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const tok = try st.grokAccessToken(true);
        defer alloc.free(tok);
        try fut.await(io);

        try std.testing.expectEqualStrings("grok-disk-rotated", tok);
        try std.testing.expect(st.hasGrokLogin());
    }

    try writeGrokSeed(alloc, io, apath, "grok-valid-180", "grok-rt-async-1", now_s + 180, issuer_url);
    {
        var server_responded = std.atomic.Value(bool).init(false);
        const SlowSrv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            responded: *std.atomic.Value(bool),

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                defer ctx.alloc.free(req);
                ctx.io.sleep(.fromMilliseconds(80), .awake) catch {};
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "200 OK",
                    "{\"access_token\":\"grok-async-rot\",\"refresh_token\":\"grok-rt-async-2\",\"expires_in\":3600}",
                );
                ctx.responded.store(true, .release);
            }
        };
        var sctx = SlowSrv{ .srv = &server, .io = io, .alloc = alloc, .responded = &server_responded };
        var fut = try io.concurrent(SlowSrv.run, .{&sctx});

        const t0 = Io.Clock.awake.now(io);
        const tok1 = try st.grokAccessToken(false);
        defer alloc.free(tok1);
        try std.testing.expectEqualStrings("grok-valid-180", tok1);
        try std.testing.expect(t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 70);

        waitForAsyncRefresh();
        try fut.await(io);
        try std.testing.expect(server_responded.load(.acquire));

        const tok2 = try st.grokAccessToken(false);
        defer alloc.free(tok2);
        try std.testing.expectEqualStrings("grok-async-rot", tok2);
    }

    try std.testing.expect(isGrokTerminalRefreshError("invalid_grant"));
    try std.testing.expect(isGrokTerminalRefreshError("invalid_client"));
    try std.testing.expect(!isGrokTerminalRefreshError("server_error"));
    inline for (.{ "invalid_grant", "invalid_client" }) |term_code| {
        try writeGrokSeed(alloc, io, apath, "grok-term-tok", "grok-rt-term", now_s + 3600, issuer_url);
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            code: []const u8,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                const body = try std.fmt.allocPrint(ctx.alloc, "{{\"error\":\"{s}\"}}", .{ctx.code});
                defer ctx.alloc.free(body);
                try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", body);
            }
        };
        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .code = term_code };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const res = st.grokAccessToken(true);
        try fut.await(io);
        try std.testing.expectError(error.NeedLogin, res);
        try std.testing.expect(!st.hasGrokLogin());
        try std.testing.expect((try st.grokStatus()) == null);
        const saved = (try st.getSavedApiKey("XAI_API_KEY")).?;
        defer alloc.free(saved);
        try std.testing.expectEqualStrings("xai-saved-key", saved);
    }

    try writeGrokSeed(alloc, io, apath, "grok-bye", "grok-rt-bye", now_s + 3600, issuer_url);
    try std.testing.expect(st.hasGrokLogin());
    try std.testing.expect(try st.logoutGrok());
    try std.testing.expect(!st.hasGrokLogin());
    try std.testing.expect(!(try st.logoutGrok()));
}

test "grokPlanSigns strict host confinement and resolveCredentials routing" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "grok-plansigns");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("XAI_API_KEY", "xai-env-key");
    try env_map.put("CUSTOM_XAI_KEY", "xai-custom-key");

    const st = AuthStore.init(alloc, io, home, &env_map);

    try std.testing.expect(!st.hasGrokLogin());
    try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, GROK_API_BASE, "XAI_API_KEY"));
    try std.testing.expect(st.grokPlanSigns(.openai_responses, .grok, GROK_API_BASE, "XAI_API_KEY"));
    try std.testing.expect(!st.grokPlanSigns(.anthropic, .grok, GROK_API_BASE, "XAI_API_KEY"));
    try std.testing.expect(!st.grokPlanSigns(.openai_chat, .grok, GROK_API_BASE, "XAI_API_KEY"));

    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    const future_exp: i64 = @divFloor(store.nowMs(io), 1000) + 3600;
    const auth_json = try std.fmt.allocPrint(alloc,
        \\{{
        \\ "active": null,
        \\ "accounts": {{}},
        \\ "grok": {{
        \\  "access_token": "grok-oauth-tok",
        \\  "refresh_token": "grok-oauth-rt",
        \\  "expires_at": {d},
        \\  "email": "grok@example.com",
        \\  "issuer": "{s}",
        \\  "client_id": "{s}"
        \\ }}
        \\}}
        \\
    , .{ future_exp, GROK_ISSUER, GROK_CLIENT_ID });
    defer alloc.free(auth_json);
    try store.writeFileAtomic(alloc, io, apath, auth_json, true);

    try std.testing.expect(st.hasGrokLogin());

    if (comptime build_options.enable_grok_oauth) {
        try std.testing.expect(st.grokPlanSigns(.openai_responses, .auto, "https://api.x.ai/v1", "XAI_API_KEY"));
        try std.testing.expect(st.grokPlanSigns(.openai_responses, .auto, "https://api.x.ai/v1/", "XAI_API_KEY"));
        try std.testing.expect(st.grokPlanSigns(.openai_responses, .auto, "https://cli-chat-proxy.grok.com/v1", "XAI_API_KEY"));
        try std.testing.expect(st.grokPlanSigns(.openai_responses, .auto, "https://cli-chat-proxy.grok.com/v1/", "XAI_API_KEY"));

        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "https://api.openai.com/v1", "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "https://api.x.ai.evil.com/v1", "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "http://api.x.ai/v1", "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "https://cli-chat-proxy.grok.com.evil.com/v1", "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "http://127.0.0.1:8080/v1", "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "", "XAI_API_KEY"));

        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, GROK_API_BASE, "CUSTOM_XAI_KEY"));
        try std.testing.expect(st.grokPlanSigns(.openai_responses, .auto, GROK_API_BASE, "UNSET_CUSTOM_KEY"));

        try std.testing.expect(!st.grokPlanSigns(.anthropic, .auto, GROK_API_BASE, "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_chat, .auto, GROK_API_BASE, "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .api_key, GROK_API_BASE, "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .none, GROK_API_BASE, "XAI_API_KEY"));

        {
            var c = try st.resolveCredentials(.openai_responses, .auto, GROK_API_BASE, "XAI_API_KEY", false);
            defer c.deinit(alloc);
            try std.testing.expect(c.is_grok_plan);
            try std.testing.expect(!c.is_chatgpt_plan);
            try std.testing.expectEqualStrings("grok", c.auth_kind);
            try std.testing.expectEqualStrings("grok-oauth-tok", c.token.?);
            try std.testing.expectEqualStrings(GROK_PROXY_API_BASE, c.effective_api_base.?);
        }
    } else {
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, GROK_API_BASE, "XAI_API_KEY"));
        {
            var c = try st.resolveCredentials(.openai_responses, .auto, GROK_API_BASE, "XAI_API_KEY", false);
            defer c.deinit(alloc);
            try std.testing.expect(!c.is_grok_plan);
            try std.testing.expectEqualStrings("api_key", c.auth_kind);
            try std.testing.expectEqualStrings("xai-env-key", c.token.?);
            try std.testing.expect(c.effective_api_base == null);
        }
        try std.testing.expectError(error.OAuthDisabled, st.resolveCredentials(.openai_responses, .grok, GROK_API_BASE, "XAI_API_KEY", false));
    }

    {
        var c = try st.resolveCredentials(.openai_responses, .api_key, GROK_API_BASE, "XAI_API_KEY", false);
        defer c.deinit(alloc);
        try std.testing.expect(!c.is_grok_plan);
        try std.testing.expect(!c.is_chatgpt_plan);
        try std.testing.expectEqualStrings("api_key", c.auth_kind);
        try std.testing.expectEqualStrings("xai-env-key", c.token.?);
        try std.testing.expect(c.effective_api_base == null);
    }

    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .grok, "https://api.openai.com/v1", "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .grok, "https://evil.com/v1", "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .grok, "http://cli-chat-proxy.grok.com/v1", "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .grok, "https://cli-chat-proxy.grok.com:8443/v1", "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .grok, "https://user:pass@cli-chat-proxy.grok.com/v1", "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.anthropic, .grok, GROK_API_BASE, "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .chatgpt, GROK_API_BASE, "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .chatgpt, "https://evil.com/v1", "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .chatgpt, "http://api.openai.com/v1", "OPENAI_API_KEY", false));
    try std.testing.expect(st.grokPlanSigns(.openai_responses, .grok, "http://127.0.0.1:9999/v1", "XAI_API_KEY"));
    try std.testing.expect(st.planSigns(.openai_responses, .chatgpt, "http://127.0.0.1:9999/v1", "OPENAI_API_KEY"));
    try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "https://cli-chat-proxy.grok.com:8443/v1", "XAI_API_KEY"));
    try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "https://user:pass@cli-chat-proxy.grok.com/v1", "XAI_API_KEY"));

    {
        var aa = std.heap.ArenaAllocator.init(alloc);
        defer aa.deinit();
        var grok_obj: json_util.ObjectMap = .empty;
        const bad_tok = try json_util.parseLeaky(aa.allocator(), "{\"access_token\":\"tok\",\"expires_in\":1e30}");
        try std.testing.expectError(error.AuthFailed, grok.applyGrokTokenResponse(aa.allocator(), &grok_obj, bad_tok, GROK_ISSUER, GROK_CLIENT_ID, 1_700_000_000.0));
    }

    {
        var aa = std.heap.ArenaAllocator.init(alloc);
        defer aa.deinit();
        const plain_st = AuthStore.init(alloc, io, home, null);
        const bad_iss = try json_util.parseLeaky(aa.allocator(), "{\"issuer\":\"http://evil.example\"}");
        try std.testing.expectEqualStrings(GROK_ISSUER, grok.effectiveGrokIssuer(plain_st, bad_iss));
        const ok_loop = try json_util.parseLeaky(aa.allocator(), "{\"issuer\":\"http://127.0.0.1:1234\"}");
        try std.testing.expectEqualStrings("http://127.0.0.1:1234", grok.effectiveGrokIssuer(plain_st, ok_loop));
    }

    if (comptime build_options.enable_grok_oauth) {
        const soon_exp: i64 = @divFloor(store.nowMs(io), 1000) + 30;
        const short_json = try std.fmt.allocPrint(alloc,
            \\{{ "active": null, "accounts": {{}}, "grok": {{ "access_token": "grok-short-only", "expires_at": {d}, "issuer": "{s}", "client_id": "{s}" }} }}
        , .{ soon_exp, GROK_ISSUER, GROK_CLIENT_ID });
        defer alloc.free(short_json);
        try store.writeFileAtomic(alloc, io, apath, short_json, true);
        try std.testing.expect(st.hasGrokLogin());
        const tok = try st.grokAccessToken(false);
        defer alloc.free(tok);
        try std.testing.expectEqualStrings("grok-short-only", tok);
    }
}

test "codex token apply, strict path prefix pin, loopback non-leak, API-key refusal, and auto precedence" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const home = try testTmpHome(alloc, io, "codex-sec");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. Token apply extracts account_id & email from id_token and rejects missing account_id.
    const id_tok = try testMakeJwt(alloc,
        \\{"sub":"codex-u1","email":"codex@example.com","https://api.openai.com/auth":{"chatgpt_account_id":"acct-codex-1"}}
    );
    defer alloc.free(id_tok);
    const tok_json = try std.fmt.allocPrint(alloc, "{{\"access_token\":\"codex-at\",\"refresh_token\":\"codex-rt\",\"expires_in\":3600,\"id_token\":\"{s}\"}}", .{id_tok});
    defer alloc.free(tok_json);
    const tok_val = try json_util.parseLeaky(aa, tok_json);
    var codex_obj: json_util.ObjectMap = .empty;
    try codex.applyCodexTokenResponse(aa, &codex_obj, tok_val, 1_700_000_000.0, true);
    try std.testing.expectEqualStrings("acct-codex-1", json_util.getString(.{ .object = codex_obj }, "account_id").?);
    try std.testing.expectEqualStrings("codex@example.com", json_util.getString(.{ .object = codex_obj }, "email").?);

    const missing_acct = try json_util.parseLeaky(aa, "{\"access_token\":\"codex-at\",\"refresh_token\":\"codex-rt\",\"expires_in\":3600}");
    var missing_obj: json_util.ObjectMap = .empty;
    try std.testing.expectError(error.AuthFailed, codex.applyCodexTokenResponse(aa, &missing_obj, missing_acct, 1_700_000_000.0, true));

    // 2. Strict path prefix pinning on isAllowedExplicitOAuthBase(., .codex).
    try std.testing.expect(util.isAllowedExplicitOAuthBase("", .codex));
    try std.testing.expect(util.isAllowedExplicitOAuthBase(CODEX_API_BASE, .codex));
    try std.testing.expect(util.isAllowedExplicitOAuthBase(CODEX_API_BASE ++ "/", .codex));
    try std.testing.expect(util.isAllowedExplicitOAuthBase("https://api.openai.com/v1", .codex));
    try std.testing.expect(util.isAllowedExplicitOAuthBase("https://api.openai.com/v1/", .codex));
    try std.testing.expect(util.isAllowedExplicitOAuthBase("http://127.0.0.1:9999/v1", .codex));
    try std.testing.expect(util.isAllowedExplicitOAuthBase("http://localhost:8080/v1", .codex));

    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://api.openai.com/other", .codex));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://api.openai.com/v1/other", .codex));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://api.openai.com", .codex));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://chatgpt.com/other/backend-api/codex", .codex));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://chatgpt.com/backend-api/codex-evil", .codex));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://chatgpt.com/backend-api/codex/../secret", .codex));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://chatgpt.com/backend-api/codex/%2e%2e/secret", .codex));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://chatgpt.com:8443/backend-api/codex", .codex));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("http://chatgpt.com/backend-api/codex", .codex));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://user:pass@chatgpt.com/backend-api/codex", .codex));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://evil.com/v1", .codex));

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("OPENAI_API_KEY", "sk-openai");
    const st = AuthStore.init(alloc, io, home, &env_map);
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);

    // 3. Explicit --auth codex fails closed on untrusted endpoints and wrong providers.
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .codex, "https://evil.com/v1", "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .codex, "https://api.openai.com/other", "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .codex, "https://chatgpt.com/other/backend-api/codex", "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .codex, "https://chatgpt.com/backend-api/codex-evil", "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.anthropic, .codex, CODEX_API_BASE, "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_chat, .codex, CODEX_API_BASE, "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .chatgpt, CODEX_API_BASE, "OPENAI_API_KEY", false));

    // 4. Fix C2: NEVER send an API key to CODEX_API_BASE under `--auth auto` or `--auth api_key`.
    const expected_c2_err = if (comptime build_options.enable_codex_oauth) error.NeedLogin else error.OAuthDisabled;
    try std.testing.expectError(expected_c2_err, st.resolveCredentials(.openai_responses, .auto, CODEX_API_BASE, "OPENAI_API_KEY", false));
    try std.testing.expectError(expected_c2_err, st.resolveCredentials(.openai_responses, .auto, CODEX_API_BASE ++ "/", "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .api_key, CODEX_API_BASE, "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.anthropic, .auto, CODEX_API_BASE, "ANTHROPIC_API_KEY", false));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://api.openai.com/other", .chatgpt));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://api.x.ai/v1/../other", .grok));
    try std.testing.expect(util.isExactOpenAiApiBase("https://API.OPENAI.COM:443/v1/"));

    // Plaintext remote HANDZ_AUTH_BASE fails closed for ChatGPT login too.
    if (comptime build_options.enable_chatgpt_oauth) {
        var bad_env = std.process.Environ.Map.init(alloc);
        defer bad_env.deinit();
        try bad_env.put("HANDZ_AUTH_BASE", "http://evil.example");
        const bad_cg = AuthStore.init(alloc, io, home, &bad_env);
        try std.testing.expectError(error.InvalidOAuthEndpoint, bad_cg.loginChatGpt(.{}));
    }

    const future_exp: i64 = @divFloor(store.nowMs(io), 1000) + 3600;
    const past_exp: i64 = @divFloor(store.nowMs(io), 1000) - 120;

    // Entry missing account_id is NOT treated as a valid Codex login.
    {
        const broken_seed = try std.fmt.allocPrint(alloc,
            \\{{"accounts":{{}},"codex":{{"access_token":"codex-no-acct","refresh_token":"codex-rt","expires_at":{d}}}}}
        , .{future_exp});
        defer alloc.free(broken_seed);
        try store.writeFileAtomic(alloc, io, apath, broken_seed, true);
        try std.testing.expect(!st.hasCodexLogin());
    }

    if (comptime build_options.enable_codex_oauth) {
        const seed = try std.fmt.allocPrint(alloc,
            \\{{"accounts":{{}},"codex":{{"access_token":"codex-live","refresh_token":"codex-rt","expires_at":{d},"account_id":"acct-codex-1","email":"codex@example.com"}}}}
        , .{future_exp});
        defer alloc.free(seed);
        try store.writeFileAtomic(alloc, io, apath, seed, true);
        try std.testing.expect(st.hasCodexLogin());

        // Single-read codexStatus reports active, expired+refreshable, expired+no-refresh, and absent.
        {
            var cs = (try st.codexStatus()).?;
            defer cs.deinit(alloc);
            try std.testing.expectEqualStrings("codex@example.com", cs.email.?);
            try std.testing.expect(!cs.expired);
            try std.testing.expect(cs.has_refresh);
        }

        // Fix C1: NEVER leak Codex OAuth token to loopback or arbitrary paths under `--auth auto`!
        try std.testing.expect(!st.codexPlanSigns(.openai_responses, .auto, "http://127.0.0.1:8080/v1", "OPENAI_API_KEY"));
        try std.testing.expect(!st.codexPlanSigns(.openai_responses, .auto, "http://localhost:8080/v1", "OPENAI_API_KEY"));
        try std.testing.expect(!st.codexPlanSigns(.openai_responses, .auto, "http://[::1]:8080/v1", "OPENAI_API_KEY"));
        try std.testing.expect(!st.codexPlanSigns(.openai_responses, .auto, "https://api.openai.com/other", "OPENAI_API_KEY"));
        try std.testing.expect(!st.codexPlanSigns(.openai_responses, .auto, "https://chatgpt.com/other/backend-api/codex", "OPENAI_API_KEY"));
        try std.testing.expect(!st.codexPlanSigns(.openai_responses, .auto, "https://chatgpt.com/backend-api/codex-evil", "OPENAI_API_KEY"));
        {
            var loop_c = try st.resolveCredentials(.openai_responses, .auto, "http://127.0.0.1:8080/v1", "OPENAI_API_KEY", false);
            defer loop_c.deinit(alloc);
            try std.testing.expect(!loop_c.is_codex_plan);
            try std.testing.expectEqualStrings("api_key", loop_c.auth_kind);
            try std.testing.expectEqualStrings("sk-openai", loop_c.token.?);
        }

        // With OPENAI_API_KEY present: api.openai.com/v1 uses API key, CODEX_API_BASE uses Codex OAuth.
        try std.testing.expect(!st.codexPlanSigns(.openai_responses, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY"));
        try std.testing.expect(st.codexPlanSigns(.openai_responses, .auto, CODEX_API_BASE, "OPENAI_API_KEY"));
        try std.testing.expect(st.codexPlanSigns(.openai_responses, .auto, CODEX_API_BASE ++ "/", "OPENAI_API_KEY"));
        {
            var c = try st.resolveCredentials(.openai_responses, .codex, CODEX_API_BASE, "OPENAI_API_KEY", false);
            defer c.deinit(alloc);
            try std.testing.expect(c.is_codex_plan);
            try std.testing.expect(!c.is_chatgpt_plan);
            try std.testing.expectEqualStrings("codex", c.auth_kind);
            try std.testing.expectEqualStrings("codex-live", c.token.?);
            try std.testing.expectEqualStrings("acct-codex-1", c.chatgpt_account_id.?);
            try std.testing.expectEqualStrings(CODEX_API_BASE, c.effective_api_base.?);
        }

        // Without OPENAI_API_KEY: api.openai.com/v1 falls back to Codex, but loopback STILL refuses!
        var env_no_key = std.process.Environ.Map.init(alloc);
        defer env_no_key.deinit();
        const st2 = AuthStore.init(alloc, io, home, &env_no_key);
        try std.testing.expect(!st2.codexPlanSigns(.openai_responses, .auto, "http://127.0.0.1:8080/v1", "OPENAI_API_KEY"));
        {
            var loop_none = try st2.resolveCredentials(.openai_responses, .auto, "http://127.0.0.1:8080/v1", "OPENAI_API_KEY", false);
            defer loop_none.deinit(alloc);
            try std.testing.expect(!loop_none.is_codex_plan);
            try std.testing.expectEqualStrings("none", loop_none.auth_kind);
            try std.testing.expect(loop_none.token == null);
        }
        try std.testing.expect(st2.codexPlanSigns(.openai_responses, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY"));
        {
            var auto_c = try st2.resolveCredentials(.openai_responses, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY", false);
            defer auto_c.deinit(alloc);
            try std.testing.expect(auto_c.is_codex_plan);
            try std.testing.expectEqualStrings("acct-codex-1", auto_c.chatgpt_account_id.?);
        }

        // ChatGPT Sign-in takes precedence over Codex on api.openai.com/v1.
        if (comptime build_options.enable_chatgpt_oauth) {
            const both = try std.fmt.allocPrint(alloc,
                \\{{"active":"user-1","accounts":{{"user-1":{{"subject":"user-1","email":"dev@example.com","access_token":"siwc-live","refresh_token":"siwc-rt","expires_at":{d},"plan_usage":true}}}},"codex":{{"access_token":"codex-live","refresh_token":"codex-rt","expires_at":{d},"account_id":"acct-codex-1"}}}}
            , .{ future_exp, future_exp });
            defer alloc.free(both);
            try store.writeFileAtomic(alloc, io, apath, both, true);
            try std.testing.expect(st2.hasChatGptLogin());
            try std.testing.expect(st2.hasCodexLogin());
            try std.testing.expect(!st2.codexPlanSigns(.openai_responses, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY"));
            var siwc = try st2.resolveCredentials(.openai_responses, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY", false);
            defer siwc.deinit(alloc);
            try std.testing.expect(siwc.is_chatgpt_plan);
            try std.testing.expect(!siwc.is_codex_plan);
            try std.testing.expectEqualStrings("siwc-live", siwc.token.?);
        }

        // Missing account_id on cached codex entry fails closed with NeedLogin (and leaks 0 bytes).
        {
            const no_acct = try std.fmt.allocPrint(alloc,
                \\{{"accounts":{{}},"codex":{{"access_token":"codex-no-acct","refresh_token":"codex-rt","expires_at":{d}}}}}
            , .{future_exp});
            defer alloc.free(no_acct);
            try store.writeFileAtomic(alloc, io, apath, no_acct, true);
            try std.testing.expectError(error.NeedLogin, st.resolveCredentials(.openai_responses, .codex, CODEX_API_BASE, "OPENAI_API_KEY", false));
        }

        // codexStatus reflects expired+refreshable and expired+no-refresh states accurately.
        {
            const exp_ref = try std.fmt.allocPrint(alloc,
                \\{{"accounts":{{}},"codex":{{"access_token":"codex-old","refresh_token":"codex-rt","expires_at":{d},"account_id":"acct-1"}}}}
            , .{past_exp});
            defer alloc.free(exp_ref);
            try store.writeFileAtomic(alloc, io, apath, exp_ref, true);
            var cs = (try st.codexStatus()).?;
            defer cs.deinit(alloc);
            try std.testing.expect(cs.email == null);
            try std.testing.expect(cs.expired);
            try std.testing.expect(cs.has_refresh);
        }
        {
            const exp_only = try std.fmt.allocPrint(alloc,
                \\{{"accounts":{{}},"codex":{{"access_token":"codex-old","expires_at":{d},"email":"exp@example.com"}}}}
            , .{past_exp});
            defer alloc.free(exp_only);
            try store.writeFileAtomic(alloc, io, apath, exp_only, true);
            var cs = (try st.codexStatus()).?;
            defer cs.deinit(alloc);
            try std.testing.expectEqualStrings("exp@example.com", cs.email.?);
            try std.testing.expect(cs.expired);
            try std.testing.expect(!cs.has_refresh);
        }
    } else {
        try std.testing.expectError(error.OAuthDisabled, st.resolveCredentials(.openai_responses, .codex, CODEX_API_BASE, "OPENAI_API_KEY", false));
        try std.testing.expectError(error.OAuthDisabled, st.codexAccessToken(false));
        try std.testing.expectError(error.OAuthDisabled, st.loginCodexDeviceCode(true));
    }
}

test "loginCodexDeviceCode handles 403/404/429/slow_down/500, access_denied, expired_token, and invalid base" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const home = try testTmpHome(alloc, io, "codex-login");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    if (comptime !build_options.enable_codex_oauth) {
        const st_off = AuthStore.init(alloc, io, home, null);
        try std.testing.expectError(error.OAuthDisabled, st_off.loginCodexDeviceCode(true));
        return;
    }

    // Invalid plaintext remote HANDZ_CODEX_AUTH_BASE fails closed before any socket I/O.
    {
        var bad_env = std.process.Environ.Map.init(alloc);
        defer bad_env.deinit();
        try bad_env.put("HANDZ_CODEX_AUTH_BASE", "http://evil.example");
        const bad_st = AuthStore.init(alloc, io, home, &bad_env);
        try std.testing.expectError(error.InvalidOAuthEndpoint, bad_st.loginCodexDeviceCode(true));
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_CODEX_AUTH_BASE", base_url);
    try env_map.put("HANDZ_CODEX_POLL_MS", "2");
    const st = AuthStore.init(alloc, io, home, &env_map);
    try std.testing.expect(try st.setApiKey("OPENAI_API_KEY", "sk-keep-me"));

    // 1. Happy path across 403, 404, 429, 400 slow_down, 500 -> 200 PKCE -> token exchange.
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            token_req: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    ctx.alloc.free(req);
                    try testWriteHttpResponse(ctx.io, conn, "200 OK", "{\"device_auth_id\":\"dev-1\",\"user_code\":\"CODEX-1\",\"interval\":\"1\"}");
                }
                const transient = [_]struct { []const u8, []const u8 }{
                    .{ "403 Forbidden", "{\"error\":\"authorization_pending\"}" },
                    .{ "404 Not Found", "{}" },
                    .{ "429 Too Many Requests", "{\"error\":\"slow_down\"}" },
                    .{ "400 Bad Request", "{\"error\":\"slow_down\"}" },
                    .{ "500 Internal Server Error", "{\"error\":\"server_error\"}" },
                };
                for (transient) |step| {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    ctx.alloc.free(req);
                    try testWriteHttpResponse(ctx.io, conn, step[0], step[1]);
                }
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    ctx.alloc.free(req);
                    const verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
                    var digest: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
                    const enc_len = comptime std.base64.url_safe_no_pad.Encoder.calcSize(32);
                    var ch_buf: [enc_len]u8 = undefined;
                    const challenge = std.base64.url_safe_no_pad.Encoder.encode(&ch_buf, &digest);
                    const body = try std.fmt.allocPrint(ctx.alloc, "{{\"authorization_code\":\"auth-1\",\"code_verifier\":\"{s}\",\"code_challenge\":\"{s}\"}}", .{ verifier, challenge });
                    defer ctx.alloc.free(body);
                    try testWriteHttpResponse(ctx.io, conn, "200 OK", body);
                }
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.token_req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    const id_tok = try testMakeJwt(ctx.alloc,
                        \\{"sub":"codex-u1","email":"codex@example.com","https://api.openai.com/auth":{"chatgpt_account_id":"acct-codex-1"}}
                    );
                    defer ctx.alloc.free(id_tok);
                    const body = try std.fmt.allocPrint(ctx.alloc, "{{\"access_token\":\"codex-at-1\",\"refresh_token\":\"codex-rt-1\",\"expires_in\":3600,\"id_token\":\"{s}\"}}", .{id_tok});
                    defer ctx.alloc.free(body);
                    try testWriteHttpResponse(ctx.io, conn, "200 OK", body);
                }
            }
        };
        var ctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        defer if (ctx.token_req) |r| alloc.free(r);
        var fut = try io.concurrent(SrvCtx.run, .{&ctx});
        var res = try st.loginCodexDeviceCode(true);
        defer res.deinit(alloc);
        try fut.await(io);

        try std.testing.expectEqualStrings("codex@example.com", res.email.?);
        try std.testing.expect(st.hasCodexLogin());
        try std.testing.expect(std.mem.indexOf(u8, ctx.token_req.?, "POST /oauth/token HTTP/1.1") != null);
        try std.testing.expect(std.mem.indexOf(u8, ctx.token_req.?, "client_id=" ++ CODEX_CLIENT_ID) != null);
        const saved = (try st.getSavedApiKey("OPENAI_API_KEY")).?;
        defer alloc.free(saved);
        try std.testing.expectEqualStrings("sk-keep-me", saved);
    }

    // 2. access_denied and expired_token across 400 / 403 / 404 map cleanly to LoginDenied / DeviceCodeExpired.
    inline for (.{
        .{ "400 Bad Request", "access_denied", error.LoginDenied },
        .{ "403 Forbidden", "access_denied", error.LoginDenied },
        .{ "404 Not Found", "expired_token", error.DeviceCodeExpired },
        .{ "400 Bad Request", "expired_token", error.DeviceCodeExpired },
    }) |case| {
        const SrvErr = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            status_line: []const u8,
            err_code: []const u8,

            fn run(ctx: *@This()) !void {
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    ctx.alloc.free(req);
                    try testWriteHttpResponse(ctx.io, conn, "200 OK", "{\"device_auth_id\":\"dev-e\",\"user_code\":\"CODE-E\",\"interval\":1}");
                }
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    ctx.alloc.free(req);
                    const body = try std.fmt.allocPrint(ctx.alloc, "{{\"error\":\"{s}\"}}", .{ctx.err_code});
                    defer ctx.alloc.free(body);
                    try testWriteHttpResponse(ctx.io, conn, ctx.status_line, body);
                }
            }
        };
        var sctx = SrvErr{ .srv = &server, .io = io, .alloc = alloc, .status_line = case[0], .err_code = case[1] };
        var fut = try io.concurrent(SrvErr.run, .{&sctx});
        const res = st.loginCodexDeviceCode(true);
        try fut.await(io);
        try std.testing.expectError(case[2], res);
    }
}

test "logoutCodex validates issuer, reports revoked/removed, guards concurrent login race, and propagates errors" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const home = try testTmpHome(alloc, io, "codex-logout");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    // Truthful behavior even when Codex OAuth is compiled out.
    {
        const st_plain = AuthStore.init(alloc, io, home, null);
        const r0 = try st_plain.logoutCodex();
        try std.testing.expect(!r0.removed);
        try std.testing.expect(!r0.revoked);

        const apath = try st_plain.authPath(alloc);
        defer alloc.free(apath);
        try store.writeFileAtomic(alloc, io, apath, "{corrupt json", true);
        try std.testing.expect(std.meta.isError(st_plain.logoutCodex()));

        store.deleteFileAuto(io, apath);
        try store.ensureDir(io, apath);
        try std.testing.expectError(error.IsDir, st_plain.logoutCodex());
        store.deleteTreeAuto(io, apath);
    }

    if (comptime !build_options.enable_codex_oauth) return;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_CODEX_AUTH_BASE", base_url);
    const st = AuthStore.init(alloc, io, home, &env_map);
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    const future_exp: i64 = @divFloor(store.nowMs(io), 1000) + 3600;

    const writeCodexSeed = struct {
        fn call(a: Allocator, io_in: Io, path: []const u8, at: []const u8, rt: []const u8, exp: i64) !void {
            const raw = try std.fmt.allocPrint(a,
                \\{{"accounts":{{}},"codex":{{"access_token":"{s}","refresh_token":"{s}","expires_at":{d},"account_id":"acct-codex-1","email":"codex@example.com"}}}}
            , .{ at, rt, exp });
            defer a.free(raw);
            try store.writeFileAtomic(a, io_in, path, raw, true);
        }
    }.call;

    // 1. 200 OK revocation -> removed=true, revoked=true.
    try writeCodexSeed(alloc, io, apath, "codex-at-1", "codex-rt-1", future_exp);
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            req: ?[]u8 = null,
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                try testWriteHttpResponse(ctx.io, conn, "200 OK", "{}");
            }
        };
        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        defer if (sctx.req) |r| alloc.free(r);
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const res = try st.logoutCodex();
        try fut.await(io);
        try std.testing.expect(res.removed);
        try std.testing.expect(res.revoked);
        try std.testing.expect(!st.hasCodexLogin());
        try std.testing.expect(std.mem.indexOf(u8, sctx.req.?, "POST /oauth/revoke HTTP/1.1") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.req.?, "token=codex-rt-1") != null);
    }

    // 2. 500 revocation -> removed=true, revoked=false.
    try writeCodexSeed(alloc, io, apath, "codex-at-2", "codex-rt-2", future_exp);
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                try testWriteHttpResponse(ctx.io, conn, "500 Internal Server Error", "{}");
            }
        };
        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const res = try st.logoutCodex();
        try fut.await(io);
        try std.testing.expect(res.removed);
        try std.testing.expect(!res.revoked);
        try std.testing.expect(!st.hasCodexLogin());
    }

    // 3. Invalid issuer URL (plaintext remote) skips network POST, still clears locally with revoked=false.
    try writeCodexSeed(alloc, io, apath, "codex-at-3", "codex-rt-3", future_exp);
    {
        var bad_env = std.process.Environ.Map.init(alloc);
        defer bad_env.deinit();
        try bad_env.put("HANDZ_CODEX_AUTH_BASE", "http://evil.example");
        const bad_st = AuthStore.init(alloc, io, home, &bad_env);
        const res = try bad_st.logoutCodex();
        try std.testing.expect(res.removed);
        try std.testing.expect(!res.revoked);
        try std.testing.expect(!bad_st.hasCodexLogin());
    }

    // 4. Concurrent fresh login during /oauth/revoke is NOT wiped!
    try writeCodexSeed(alloc, io, apath, "codex-at-old", "codex-rt-old", future_exp);
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            apath: []const u8,
            exp: i64,
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                // Simulate concurrent `hz login codex` writing fresh credentials before revoke returns.
                try writeCodexSeed(ctx.alloc, ctx.io, ctx.apath, "codex-at-fresh", "codex-rt-fresh", ctx.exp);
                try testWriteHttpResponse(ctx.io, conn, "200 OK", "{}");
            }
        };
        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .apath = apath, .exp = future_exp };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const res = try st.logoutCodex();
        try fut.await(io);
        try std.testing.expect(!res.removed);
        try std.testing.expect(res.revoked);
        try std.testing.expect(res.concurrent_change);
        try std.testing.expect(st.hasCodexLogin());
        const tok = try st.codexAccessToken(false);
        defer alloc.free(tok);
        try std.testing.expectEqualStrings("codex-at-fresh", tok);
    }
}

test "codex refresh, concurrent rotation recovery, terminal clearing, async refresh, and OOM safety" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const home = try testTmpHome(alloc, io, "codex-refresh");
    defer {
        waitForAsyncRefresh();
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    // 1. OOM safety on applyCodexTokenResponse.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    const id_tok = try testMakeJwt(alloc,
        \\{"sub":"codex-u1","email":"codex@example.com","https://api.openai.com/auth":{"chatgpt_account_id":"acct-codex-1"}}
    );
    defer alloc.free(id_tok);
    const tok_json = try std.fmt.allocPrint(alloc, "{{\"access_token\":\"codex-at\",\"refresh_token\":\"codex-rt\",\"expires_in\":3600,\"id_token\":\"{s}\"}}", .{id_tok});
    defer alloc.free(tok_json);
    const tok_val = try json_util.parseLeaky(aa, tok_json);
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var oom_obj: json_util.ObjectMap = .empty;
    try std.testing.expectError(error.OutOfMemory, codex.applyCodexTokenResponse(failing.allocator(), &oom_obj, tok_val, 1_700_000_000.0, true));

    if (comptime !build_options.enable_codex_oauth) return;

    const codex_state = auth_store.asyncRefreshState(.codex);
    waitForAsyncRefresh();
    codex_state.last_fail_s.store(0, .release);
    codex_state.last_success_s.store(0, .release);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_CODEX_AUTH_BASE", base_url);
    const st = AuthStore.init(alloc, io, home, &env_map);
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    const now_s: i64 = @divFloor(store.nowMs(io), 1000);
    const expired: i64 = now_s - 60;

    const writeSeed = struct {
        fn call(a: Allocator, io_in: Io, path: []const u8, at: []const u8, rt: []const u8, exp: i64) !void {
            const raw = try std.fmt.allocPrint(a,
                \\{{"api_keys":{{"OPENAI_API_KEY":"sk-keep"}},"codex":{{"access_token":"{s}","refresh_token":"{s}","expires_at":{d},"account_id":"acct-codex-1","email":"codex@example.com"}}}}
            , .{ at, rt, exp });
            defer a.free(raw);
            try store.writeFileAtomic(a, io_in, path, raw, true);
        }
    }.call;

    // 2. OOM checkAllAllocationFailures on codexStatus and cached resolveCredentials(.codex).
    try writeSeed(alloc, io, apath, "codex-oom-at", "codex-oom-rt", now_s + 3600);
    {
        const OomCtx = struct {
            io: Io,
            home: []const u8,
            fn run(a: Allocator, ctx: @This()) !void {
                const s = AuthStore.init(a, ctx.io, ctx.home, null);
                var status = (try s.codexStatus()).?;
                defer status.deinit(a);
                try std.testing.expectEqualStrings("codex@example.com", status.email.?);
                var creds = try s.resolveCredentials(.openai_responses, .codex, CODEX_API_BASE, null, false);
                defer creds.deinit(a);
                try std.testing.expectEqualStrings("codex-oom-at", creds.token.?);
                try std.testing.expectEqualStrings("acct-codex-1", creds.chatgpt_account_id.?);
            }
        };
        try std.testing.checkAllAllocationFailures(alloc, OomCtx.run, .{OomCtx{ .io = io, .home = home }});
    }

    // 3. Synchronous refresh on expired token.
    try writeSeed(alloc, io, apath, "codex-old", "codex-rt-1", expired);
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            id_tok: []const u8,
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                const body = try std.fmt.allocPrint(ctx.alloc, "{{\"access_token\":\"codex-new\",\"refresh_token\":\"codex-rt-2\",\"expires_in\":3600,\"id_token\":\"{s}\"}}", .{ctx.id_tok});
                defer ctx.alloc.free(body);
                try testWriteHttpResponse(ctx.io, conn, "200 OK", body);
            }
        };
        var ctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .id_tok = id_tok };
        var fut = try io.concurrent(SrvCtx.run, .{&ctx});
        const tok = try st.codexAccessToken(false);
        defer alloc.free(tok);
        try fut.await(io);
        try std.testing.expectEqualStrings("codex-new", tok);
    }

    // 4. Concurrent-rotation recovery on invalid_grant: never wipe rotated token from another process.
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            apath: []const u8,
            exp: i64,
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                try writeSeed(ctx.alloc, ctx.io, ctx.apath, "codex-disk-rot", "codex-rt-3", ctx.exp);
                try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", "{\"error\":\"invalid_grant\"}");
            }
        };
        var ctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .apath = apath, .exp = now_s + 3600 };
        var fut = try io.concurrent(SrvCtx.run, .{&ctx});
        const tok = try st.codexAccessToken(true);
        defer alloc.free(tok);
        try fut.await(io);
        try std.testing.expectEqualStrings("codex-disk-rot", tok);
        try std.testing.expect(st.hasCodexLogin());
    }

    // 5. Two-tier async background refresh for 180s TTL.
    try writeSeed(alloc, io, apath, "codex-valid-180", "codex-rt-async-1", now_s + 180);
    {
        var server_responded = std.atomic.Value(bool).init(false);
        const SlowSrv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            id_tok: []const u8,
            responded: *std.atomic.Value(bool),
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                ctx.io.sleep(.fromMilliseconds(80), .awake) catch {};
                const body = try std.fmt.allocPrint(ctx.alloc, "{{\"access_token\":\"codex-async-rot\",\"refresh_token\":\"codex-rt-async-2\",\"expires_in\":3600,\"id_token\":\"{s}\"}}", .{ctx.id_tok});
                defer ctx.alloc.free(body);
                try testWriteHttpResponse(ctx.io, conn, "200 OK", body);
                ctx.responded.store(true, .release);
            }
        };
        var sctx = SlowSrv{ .srv = &server, .io = io, .alloc = alloc, .id_tok = id_tok, .responded = &server_responded };
        var fut = try io.concurrent(SlowSrv.run, .{&sctx});

        const t0 = Io.Clock.awake.now(io);
        const tok1 = try st.codexAccessToken(false);
        defer alloc.free(tok1);
        try std.testing.expectEqualStrings("codex-valid-180", tok1);
        try std.testing.expect(t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 70);

        waitForAsyncRefresh();
        try fut.await(io);
        try std.testing.expect(server_responded.load(.acquire));

        const tok2 = try st.codexAccessToken(false);
        defer alloc.free(tok2);
        try std.testing.expectEqualStrings("codex-async-rot", tok2);
    }

    // 6. Confirmed terminal invalid_grant clears "codex" while preserving api_keys.
    try writeSeed(alloc, io, apath, "codex-term", "codex-rt-term", now_s + 3600);
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", "{\"error\":\"invalid_grant\"}");
            }
        };
        var ctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&ctx});
        const res = st.codexAccessToken(true);
        try fut.await(io);
        try std.testing.expectError(error.NeedLogin, res);
        try std.testing.expect(!st.hasCodexLogin());
        try std.testing.expect((try st.codexStatus()) == null);
        const saved = (try st.getSavedApiKey("OPENAI_API_KEY")).?;
        defer alloc.free(saved);
        try std.testing.expectEqualStrings("sk-keep", saved);
    }

    // 7. Plaintext remote HANDZ_CODEX_AUTH_BASE fails closed on refresh with InvalidOAuthEndpoint.
    try writeSeed(alloc, io, apath, "codex-old", "codex-rt-1", expired);
    try env_map.put("HANDZ_CODEX_AUTH_BASE", "http://evil.example");
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.codexAccessToken(true));
}

test "claudePlanSigns, origin pin, API-key preference, and isolated store" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const home = try testTmpHome(alloc, io, "claude-route");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    const st = AuthStore.init(alloc, io, home, &env_map);
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);

    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://evil.example", .claude));
    try std.testing.expect(!util.isAllowedExplicitOAuthBase("https://api.anthropic.com/v1", .claude));
    try std.testing.expect(util.isAllowedExplicitOAuthBase("https://api.anthropic.com", .claude));
    try std.testing.expect(util.isAllowedExplicitOAuthBase("http://127.0.0.1:9", .claude));
    try std.testing.expect(util.isExactAnthropicApiBase(""));
    try std.testing.expect(util.isExactAnthropicApiBase("https://api.anthropic.com/"));

    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.anthropic, .claude, "https://evil.example", "ANTHROPIC_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .claude, "https://api.anthropic.com", "ANTHROPIC_API_KEY", false));
    const expected_login = if (comptime build_options.enable_claude_oauth) error.NeedLogin else error.OAuthDisabled;
    try std.testing.expectError(expected_login, st.resolveCredentials(.anthropic, .claude, "https://api.anthropic.com", null, false));

    try env_map.put("ANTHROPIC_API_KEY", "sk-ant-route");
    var api_creds = try st.resolveCredentials(.anthropic, .auto, "https://api.anthropic.com", "ANTHROPIC_API_KEY", false);
    defer api_creds.deinit(alloc);
    try std.testing.expectEqualStrings("api_key", api_creds.auth_kind);
    try std.testing.expect(!api_creds.is_claude_plan);

    if (comptime !build_options.enable_claude_oauth) return;

    const future: i64 = @divFloor(store.nowMs(io), 1000) + 3600;
    const dev_id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    // Missing or empty device_id fails hasClaudeLogin and claudeResolvedCreds (NeedLogin, no leak).
    {
        const no_dev = try std.fmt.allocPrint(alloc,
            \\{{"claude":{{"access_token":"claude-live","refresh_token":"claude-rt","expires_at":{d},"account_uuid":"acct-claude"}}}}
        , .{future});
        defer alloc.free(no_dev);
        try store.writeFileAtomic(alloc, io, apath, no_dev, true);
        try std.testing.expect(!st.hasClaudeLogin());
        try std.testing.expectError(error.NeedLogin, st.claudeResolvedCreds(false));

        const empty_dev = try std.fmt.allocPrint(alloc,
            \\{{"claude":{{"access_token":"claude-live","refresh_token":"claude-rt","expires_at":{d},"account_uuid":"acct-claude","device_id":""}}}}
        , .{future});
        defer alloc.free(empty_dev);
        try store.writeFileAtomic(alloc, io, apath, empty_dev, true);
        try std.testing.expect(!st.hasClaudeLogin());
        try std.testing.expectError(error.NeedLogin, st.claudeResolvedCreds(false));
    }

    const seed = try std.fmt.allocPrint(alloc,
        \\{{"claude":{{"access_token":"claude-live","refresh_token":"claude-rt","expires_at":{d},"account_uuid":"acct-claude","device_id":"{s}","client_id":"{s}"}}}}
    , .{ future, dev_id, auth.CLAUDE_CLIENT_ID });
    defer alloc.free(seed);
    try store.writeFileAtomic(alloc, io, apath, seed, true);

    try std.testing.expect(st.hasClaudeLogin());
    // #15: claudePlanSigns returns false under .auto when ANTHROPIC_API_KEY is set, while explicit .claude stays true.
    try std.testing.expect(!st.claudePlanSigns(.anthropic, .auto, "https://api.anthropic.com", "ANTHROPIC_API_KEY"));
    try std.testing.expect(!st.claudePlanSigns(.anthropic, .auto, "https://api.anthropic.com", null));
    try std.testing.expect(st.claudePlanSigns(.anthropic, .claude, "https://api.anthropic.com", "ANTHROPIC_API_KEY"));
    try std.testing.expect(!st.claudePlanSigns(.anthropic, .claude, "https://evil.example", "ANTHROPIC_API_KEY"));

    var claude_creds = try st.resolveCredentials(.anthropic, .claude, "https://api.anthropic.com", "ANTHROPIC_API_KEY", false);
    defer claude_creds.deinit(alloc);
    try std.testing.expectEqualStrings("claude", claude_creds.auth_kind);
    try std.testing.expect(claude_creds.is_claude_plan);
    try std.testing.expect(claude_creds.effective_api_base == null);
    try std.testing.expectEqualStrings("claude-live", claude_creds.token.?);
    try std.testing.expectEqualStrings("acct-claude", claude_creds.claude_account_uuid.?);
    try std.testing.expectEqualStrings(dev_id, claude_creds.claude_device_id.?);

    var auto_key = try st.resolveCredentials(.anthropic, .auto, "https://api.anthropic.com", "ANTHROPIC_API_KEY", false);
    defer auto_key.deinit(alloc);
    try std.testing.expectEqualStrings("api_key", auto_key.auth_kind);

    _ = env_map.swapRemove("ANTHROPIC_API_KEY");
    try std.testing.expect(st.claudePlanSigns(.anthropic, .auto, "https://api.anthropic.com", null));
    try std.testing.expect(st.claudePlanSigns(.anthropic, .auto, "https://api.anthropic.com", "ANTHROPIC_API_KEY"));
    var auto_oauth = try st.resolveCredentials(.anthropic, .auto, "https://api.anthropic.com", null, false);
    defer auto_oauth.deinit(alloc);
    try std.testing.expectEqualStrings("claude", auto_oauth.auth_kind);
    try std.testing.expectEqualStrings(dev_id, auto_oauth.claude_device_id.?);

    try std.testing.expect(try st.logoutClaude());
    try std.testing.expect(!st.hasClaudeLogin());
}

test "applyClaudeTokenResponse validates refresh_token and float-to-int expiration bounds" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();

    // Rejects empty refresh_token on require_refresh = true (both empty obj and pre-populated obj).
    {
        const v = try json_util.parseLeaky(aa, "{\"access_token\":\"at-1\",\"refresh_token\":\"\",\"expires_in\":3600}");
        var obj: json_util.ObjectMap = .empty;
        try std.testing.expectError(error.AuthFailed, claude.applyClaudeTokenResponse(aa, &obj, v, 1_700_000_000.0, true));

        try json_util.putString(aa, &obj, "refresh_token", "prior-rt");
        try std.testing.expectError(error.AuthFailed, claude.applyClaudeTokenResponse(aa, &obj, v, 1_700_000_000.0, true));

        // On require_refresh = false, empty refresh_token keeps existing refresh_token.
        try claude.applyClaudeTokenResponse(aa, &obj, v, 1_700_000_000.0, false);
        try std.testing.expectEqualStrings("prior-rt", json_util.getString(util.Value{ .object = obj }, "refresh_token").?);
    }

    // Rejects non-finite and >= 9.0e18 expires_in / now_s / existing expires_at.
    {
        const v_ok = try json_util.parseLeaky(aa, "{\"access_token\":\"at-1\",\"refresh_token\":\"rt-1\",\"expires_in\":3600}");
        const v_no_ei = try json_util.parseLeaky(aa, "{\"access_token\":\"at-1\",\"refresh_token\":\"rt-1\"}");
        const bad_nows = [_]f64{
            std.math.nan(f64),
            std.math.inf(f64),
            -std.math.inf(f64),
            9.0e18,
            -10_000.0,
        };
        for (bad_nows) |bad_now| {
            var obj1: json_util.ObjectMap = .empty;
            try std.testing.expectError(error.AuthFailed, claude.applyClaudeTokenResponse(aa, &obj1, v_ok, bad_now, true));
            var obj2: json_util.ObjectMap = .empty;
            try std.testing.expectError(error.AuthFailed, claude.applyClaudeTokenResponse(aa, &obj2, v_no_ei, bad_now, true));
        }

        const v_bad_ei = try json_util.parseLeaky(aa, "{\"access_token\":\"at-1\",\"refresh_token\":\"rt-1\",\"expires_in\":1e20}");
        var obj_ei: json_util.ObjectMap = .empty;
        try std.testing.expectError(error.AuthFailed, claude.applyClaudeTokenResponse(aa, &obj_ei, v_bad_ei, 1_700_000_000.0, true));

        const bad_prevs = [_]f64{ std.math.nan(f64), std.math.inf(f64), 9.0e18, 1.0e20 };
        for (bad_prevs) |bad_prev| {
            var obj_prev: json_util.ObjectMap = .empty;
            try json_util.putFloat(aa, &obj_prev, "expires_at", bad_prev);
            try std.testing.expectError(error.AuthFailed, claude.applyClaudeTokenResponse(aa, &obj_prev, v_no_ei, 1_700_000_000.0, false));
        }

        // Valid previous expires_at is preserved on refresh when expires_in is omitted.
        var obj_keep: json_util.ObjectMap = .empty;
        try json_util.putInt(aa, &obj_keep, "expires_at", 1_700_005_000);
        try claude.applyClaudeTokenResponse(aa, &obj_keep, v_no_ei, 1_700_000_000.0, false);
        try std.testing.expectEqual(@as(i64, 1_700_005_000), json_util.getInt(util.Value{ .object = obj_keep }, "expires_at").?);
    }
}

test "loginClaude handles code#state, callback URL with fragment, PKCE, device_id preservation, status, and invalid base" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const home = try testTmpHome(alloc, io, "claude-login");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    if (comptime !build_options.enable_claude_oauth) {
        const st_off = AuthStore.init(alloc, io, home, null);
        try std.testing.expectError(error.OAuthDisabled, st_off.loginClaude(.{}));
        return;
    }

    // Invalid plaintext remote HANDZ_CLAUDE_AUTH_BASE fails closed before reading stdin.
    {
        var bad_env = std.process.Environ.Map.init(alloc);
        defer bad_env.deinit();
        try bad_env.put("HANDZ_CLAUDE_AUTH_BASE", "http://evil.example");
        const bad_st = AuthStore.init(alloc, io, home, &bad_env);
        try std.testing.expectError(error.InvalidOAuthEndpoint, bad_st.loginClaude(.{}));
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_CLAUDE_AUTH_BASE", base_url);
    const st = AuthStore.init(alloc, io, home, &env_map);
    try std.testing.expect(try st.setApiKey("ANTHROPIC_API_KEY", "sk-ant-keep"));

    const ClaudePromptBridge = struct {
        alloc: Allocator,
        io: Io,
        write_f: Io.File,
        use_callback_url: bool,
        code_to_send: []const u8,
        prompt_msg: ?[]u8 = null,
        state_out: ?[]u8 = null,
        challenge_out: ?[]u8 = null,
        wrote: bool = false,

        fn deinit(self: *@This()) void {
            if (self.prompt_msg) |m| self.alloc.free(m);
            if (self.state_out) |s| self.alloc.free(s);
            if (self.challenge_out) |c| self.alloc.free(c);
        }

        fn onNotify(ctx_ptr: ?*anyopaque, msg: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
            self.prompt_msg = self.alloc.dupe(u8, msg) catch return;
            const start = std.mem.indexOf(u8, msg, "http://") orelse return;
            const rest = msg[start..];
            const end = std.mem.indexOfAny(u8, rest, " \t\r\n") orelse rest.len;
            const url = rest[0..end];
            const q_idx = std.mem.indexOfScalar(u8, url, '?') orelse return;
            const qs = url[q_idx + 1 ..];

            var it = std.mem.splitScalar(u8, qs, '&');
            while (it.next()) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                const k = util.urlDecode(self.alloc, pair[0..eq]) catch return;
                defer self.alloc.free(k);
                const v = util.urlDecode(self.alloc, pair[eq + 1 ..]) catch return;
                if (std.mem.eql(u8, k, "state") and self.state_out == null) {
                    self.state_out = v;
                } else if (std.mem.eql(u8, k, "code_challenge") and self.challenge_out == null) {
                    self.challenge_out = v;
                } else {
                    self.alloc.free(v);
                }
            }

            const state = self.state_out orelse return;
            const line = if (self.use_callback_url)
                std.fmt.allocPrint(self.alloc, "{s}?code={s}&state={s}#ignored-frag\r\n", .{ claude.CLAUDE_REDIRECT, self.code_to_send, state }) catch return
            else
                std.fmt.allocPrint(self.alloc, "{s}#{s}\n", .{ self.code_to_send, state }) catch return;
            defer self.alloc.free(line);

            var wbuf: [512]u8 = undefined;
            var fw: Io.File.Writer = .initStreaming(self.write_f, self.io, &wbuf);
            fw.interface.writeAll(line) catch return;
            fw.interface.flush() catch return;
            self.wrote = true;
        }
    };

    const FakeClaudeSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        response_body: []const u8,
        captured: ?[]u8 = null,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            ctx.captured = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
            try testWriteHttpResponse(ctx.io, conn, "200 OK", ctx.response_body);
        }
    };

    // 1. First login using `code#state`: verify PKCE verifier, prompt text, status, and generated 64-hex device_id.
    var first_device_id: []u8 = &.{};
    defer if (first_device_id.len > 0) alloc.free(first_device_id);
    {
        const cb_path = try std.fmt.allocPrint(alloc, "{s}/cb1.txt", .{home});
        defer alloc.free(cb_path);
        const write_f = try store.createFileAuto(io, cb_path, .{ .truncate = true, .read = false });
        defer write_f.close(io);
        const read_f = try store.openFileAuto(io, cb_path, .{ .mode = .read_only });
        defer read_f.close(io);

        var bridge = ClaudePromptBridge{
            .alloc = alloc,
            .io = io,
            .write_f = write_f,
            .use_callback_url = false,
            .code_to_send = "claude-code-001",
        };
        defer bridge.deinit();

        var srv_ctx = FakeClaudeSrv{
            .srv = &server,
            .io = io,
            .alloc = alloc,
            .response_body = "{\"access_token\":\"claude-at-1\",\"refresh_token\":\"claude-rt-1\",\"expires_in\":3600,\"account\":{\"uuid\":\"acct-uuid-1\"}}",
        };
        defer if (srv_ctx.captured) |c| alloc.free(c);

        var fut = try io.concurrent(FakeClaudeSrv.run, .{&srv_ctx});
        var res = try st.loginClaude(.{
            .in_file = read_f,
            .notify_ctx = @ptrCast(&bridge),
            .notify_fn = ClaudePromptBridge.onNotify,
        });
        defer res.deinit(alloc);
        try fut.await(io);

        try std.testing.expect(bridge.wrote);
        try std.testing.expect(std.mem.indexOf(u8, bridge.prompt_msg.?, "After approving, paste the code#state or callback URL here: ") != null);
        try std.testing.expectEqualStrings("acct-uuid-1", res.account_uuid.?);
        try std.testing.expect(st.hasClaudeLogin());

        // Verify token exchange request JSON & PKCE verifier match challenge from authorize URL.
        const cap = srv_ctx.captured.?;
        try std.testing.expect(std.mem.indexOf(u8, cap, "POST /v1/oauth/token HTTP/1.1") != null);
        const body_start = (std.mem.indexOf(u8, cap, "\r\n\r\n") orelse unreachable) + 4;
        var pa = std.heap.ArenaAllocator.init(alloc);
        defer pa.deinit();
        const req_val = try json_util.parseLeaky(pa.allocator(), cap[body_start..]);
        try std.testing.expectEqualStrings("authorization_code", json_util.getString(req_val, "grant_type").?);
        try std.testing.expectEqualStrings("claude-code-001", json_util.getString(req_val, "code").?);
        try std.testing.expectEqualStrings(claude.CLAUDE_CLIENT_ID, json_util.getString(req_val, "client_id").?);
        try std.testing.expectEqualStrings(claude.CLAUDE_REDIRECT, json_util.getString(req_val, "redirect_uri").?);
        try std.testing.expectEqualStrings(bridge.state_out.?, json_util.getString(req_val, "state").?);
        const verifier = json_util.getString(req_val, "code_verifier").?;
        try std.testing.expect(util.pkceMatches(verifier, bridge.challenge_out.?));

        var status = (try st.claudeStatus()).?;
        defer status.deinit(alloc);
        try std.testing.expectEqualStrings("acct-uuid-1", status.account_uuid.?);
        try std.testing.expect(!status.expired);
        try std.testing.expect(status.has_refresh);

        var creds = try st.claudeResolvedCreds(false);
        defer creds.deinit(alloc);
        try std.testing.expectEqualStrings("claude-at-1", creds.token.?);
        try std.testing.expectEqualStrings("acct-uuid-1", creds.claude_account_uuid.?);
        try std.testing.expectEqual(@as(usize, 64), creds.claude_device_id.?.len);
        first_device_id = try alloc.dupe(u8, creds.claude_device_id.?);

        const saved = (try st.getSavedApiKey("ANTHROPIC_API_KEY")).?;
        defer alloc.free(saved);
        try std.testing.expectEqualStrings("sk-ant-keep", saved);
    }

    // 2. In-place re-login via callback URL with #fragment preserves existing 64-hex device_id under lock.
    {
        const cb_path = try std.fmt.allocPrint(alloc, "{s}/cb2.txt", .{home});
        defer alloc.free(cb_path);
        const write_f = try store.createFileAuto(io, cb_path, .{ .truncate = true, .read = false });
        defer write_f.close(io);
        const read_f = try store.openFileAuto(io, cb_path, .{ .mode = .read_only });
        defer read_f.close(io);

        var bridge = ClaudePromptBridge{
            .alloc = alloc,
            .io = io,
            .write_f = write_f,
            .use_callback_url = true,
            .code_to_send = "claude-code-002",
        };
        defer bridge.deinit();

        var srv_ctx = FakeClaudeSrv{
            .srv = &server,
            .io = io,
            .alloc = alloc,
            .response_body = "{\"access_token\":\"claude-at-2\",\"refresh_token\":\"claude-rt-2\",\"expires_in\":3600,\"account_uuid\":\"acct-uuid-2\"}",
        };
        defer if (srv_ctx.captured) |c| alloc.free(c);

        var fut = try io.concurrent(FakeClaudeSrv.run, .{&srv_ctx});
        var res = try st.loginClaude(.{
            .in_file = read_f,
            .notify_ctx = @ptrCast(&bridge),
            .notify_fn = ClaudePromptBridge.onNotify,
        });
        defer res.deinit(alloc);
        try fut.await(io);

        try std.testing.expectEqualStrings("acct-uuid-2", res.account_uuid.?);
        var creds = try st.claudeResolvedCreds(false);
        defer creds.deinit(alloc);
        try std.testing.expectEqualStrings("claude-at-2", creds.token.?);
        try std.testing.expectEqualStrings("acct-uuid-2", creds.claude_account_uuid.?);
        try std.testing.expectEqualStrings(first_device_id, creds.claude_device_id.?);
    }
}

test "claude refresh, concurrent rotation recovery, terminal clearing, async refresh, race-free logout, and OOM safety" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const home = try testTmpHome(alloc, io, "claude-refresh");
    defer {
        waitForAsyncRefresh();
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    // 1. OOM safety on applyClaudeTokenResponse.
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const tok_val = try json_util.parseLeaky(arena.allocator(), "{\"access_token\":\"claude-at\",\"refresh_token\":\"claude-rt\",\"expires_in\":3600,\"account_uuid\":\"acct-1\"}");
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        var oom_obj: json_util.ObjectMap = .empty;
        try std.testing.expectError(error.OutOfMemory, claude.applyClaudeTokenResponse(failing.allocator(), &oom_obj, tok_val, 1_700_000_000.0, true));
    }

    // 2. logoutClaude truthful behavior even when Claude OAuth is compiled out.
    {
        const st_plain = AuthStore.init(alloc, io, home, null);
        try std.testing.expect(!(try st_plain.logoutClaude()));

        const apath = try st_plain.authPath(alloc);
        defer alloc.free(apath);
        try store.writeFileAtomic(alloc, io, apath, "{corrupt json", true);
        try std.testing.expect(std.meta.isError(st_plain.logoutClaude()));

        store.deleteFileAuto(io, apath);
        try store.ensureDir(io, apath);
        try std.testing.expectError(error.IsDir, st_plain.logoutClaude());
        store.deleteTreeAuto(io, apath);
    }

    if (comptime !build_options.enable_claude_oauth) return;

    const claude_state = auth_store.asyncRefreshState(.claude);
    waitForAsyncRefresh();
    claude_state.last_fail_s.store(0, .release);
    claude_state.last_success_s.store(0, .release);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_CLAUDE_AUTH_BASE", base_url);
    const st = AuthStore.init(alloc, io, home, &env_map);
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    const now_s: i64 = @divFloor(store.nowMs(io), 1000);
    const expired: i64 = now_s - 60;
    const dev_id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    const writeSeed = struct {
        fn call(a: Allocator, io_in: Io, path: []const u8, at: []const u8, rt: []const u8, exp: i64, uuid: []const u8, dev: []const u8) !void {
            const raw = try std.fmt.allocPrint(a,
                \\{{"api_keys":{{"ANTHROPIC_API_KEY":"sk-keep"}},"claude":{{"access_token":"{s}","refresh_token":"{s}","expires_at":{d},"account_uuid":"{s}","device_id":"{s}"}}}}
            , .{ at, rt, exp, uuid, dev });
            defer a.free(raw);
            try store.writeFileAtomic(a, io_in, path, raw, true);
        }
    }.call;

    // 3. OOM checkAllAllocationFailures on claudeStatus, claudeResolvedCreds, parseClaudeAuthorizationInput, and logoutClaude.
    {
        const OomCtx = struct {
            base_alloc: Allocator,
            io: Io,
            home: []const u8,
            apath: []const u8,
            exp: i64,
            dev: []const u8,
            fn run(a: Allocator, ctx: @This()) !void {
                writeSeed(ctx.base_alloc, ctx.io, ctx.apath, "claude-oom-at", "claude-oom-rt", ctx.exp, "acct-oom", ctx.dev) catch unreachable;
                const s = AuthStore.init(a, ctx.io, ctx.home, null);
                var status = (try s.claudeStatus()).?;
                defer status.deinit(a);
                try std.testing.expectEqualStrings("acct-oom", status.account_uuid.?);

                var creds = try s.claudeResolvedCreds(false);
                defer creds.deinit(a);
                try std.testing.expectEqualStrings("claude-oom-at", creds.token.?);
                try std.testing.expectEqualStrings("acct-oom", creds.claude_account_uuid.?);
                try std.testing.expectEqualStrings(ctx.dev, creds.claude_device_id.?);

                var pa = std.heap.ArenaAllocator.init(a);
                defer pa.deinit();
                const parsed_url = try claude.parseClaudeAuthorizationInput(
                    pa.allocator(),
                    "https://platform.claude.com/oauth/code/callback?code=oom-code&state=oom-state#frag",
                    "oom-state",
                );
                try std.testing.expectEqualStrings("oom-code", parsed_url);
                const parsed_hash = try claude.parseClaudeAuthorizationInput(pa.allocator(), "oom-code#oom-state", "oom-state");
                try std.testing.expectEqualStrings("oom-code", parsed_hash);

                try std.testing.expect(try s.logoutClaude());
            }
        };
        try std.testing.checkAllAllocationFailures(alloc, OomCtx.run, .{OomCtx{
            .base_alloc = alloc,
            .io = io,
            .home = home,
            .apath = apath,
            .exp = now_s + 3600,
            .dev = dev_id,
        }});
    }

    // 4. Synchronous refresh on expired token via claudeResolvedCreds (single atomic pass).
    try writeSeed(alloc, io, apath, "claude-old", "claude-rt-1", expired, "acct-old", dev_id);
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                defer ctx.alloc.free(req);
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "200 OK",
                    "{\"access_token\":\"claude-new\",\"refresh_token\":\"claude-rt-2\",\"expires_in\":3600,\"account_uuid\":\"acct-new\"}",
                );
            }
        };
        var ctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&ctx});
        var creds = try st.claudeResolvedCreds(false);
        defer creds.deinit(alloc);
        try fut.await(io);
        try std.testing.expectEqualStrings("claude-new", creds.token.?);
        try std.testing.expectEqualStrings("acct-new", creds.claude_account_uuid.?);
        try std.testing.expectEqualStrings(dev_id, creds.claude_device_id.?);
    }

    // 5. Forced refresh + concurrent rotation recovery on invalid_grant: never wipe rotated token.
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            apath: []const u8,
            exp: i64,
            dev: []const u8,
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                try writeSeed(ctx.alloc, ctx.io, ctx.apath, "claude-disk-rot", "claude-rt-3", ctx.exp, "acct-rot", ctx.dev);
                try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", "{\"error\":\"invalid_grant\"}");
            }
        };
        var ctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .apath = apath, .exp = now_s + 3600, .dev = dev_id };
        var fut = try io.concurrent(SrvCtx.run, .{&ctx});
        var creds = try st.claudeResolvedCreds(true);
        defer creds.deinit(alloc);
        try fut.await(io);
        try std.testing.expectEqualStrings("claude-disk-rot", creds.token.?);
        try std.testing.expectEqualStrings("acct-rot", creds.claude_account_uuid.?);
        try std.testing.expectEqualStrings(dev_id, creds.claude_device_id.?);
        try std.testing.expect(st.hasClaudeLogin());
    }

    // 6. Two-tier async background refresh for 180s TTL.
    try writeSeed(alloc, io, apath, "claude-valid-180", "claude-rt-async-1", now_s + 180, "acct-async", dev_id);
    {
        var server_responded = std.atomic.Value(bool).init(false);
        const SlowSrv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            responded: *std.atomic.Value(bool),
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                ctx.io.sleep(.fromMilliseconds(80), .awake) catch {};
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "200 OK",
                    "{\"access_token\":\"claude-async-rot\",\"refresh_token\":\"claude-rt-async-2\",\"expires_in\":3600,\"account_uuid\":\"acct-async\"}",
                );
                ctx.responded.store(true, .release);
            }
        };
        var sctx = SlowSrv{ .srv = &server, .io = io, .alloc = alloc, .responded = &server_responded };
        var fut = try io.concurrent(SlowSrv.run, .{&sctx});

        const t0 = Io.Clock.awake.now(io);
        var creds1 = try st.claudeResolvedCreds(false);
        defer creds1.deinit(alloc);
        try std.testing.expectEqualStrings("claude-valid-180", creds1.token.?);
        try std.testing.expect(t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 70);

        waitForAsyncRefresh();
        try fut.await(io);
        try std.testing.expect(server_responded.load(.acquire));

        var creds2 = try st.claudeResolvedCreds(false);
        defer creds2.deinit(alloc);
        try std.testing.expectEqualStrings("claude-async-rot", creds2.token.?);
    }

    // 7. Confirmed terminal invalid_grant clears "claude" while preserving api_keys.
    try writeSeed(alloc, io, apath, "claude-term", "claude-rt-term", now_s + 3600, "acct-term", dev_id);
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", "{\"error\":\"invalid_grant\"}");
            }
        };
        var ctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&ctx});
        const res = st.claudeResolvedCreds(true);
        try fut.await(io);
        try std.testing.expectError(error.NeedLogin, res);
        try std.testing.expect(!st.hasClaudeLogin());
        try std.testing.expect((try st.claudeStatus()) == null);
        const saved = (try st.getSavedApiKey("ANTHROPIC_API_KEY")).?;
        defer alloc.free(saved);
        try std.testing.expectEqualStrings("sk-keep", saved);
    }

    // 8. Plaintext remote HANDZ_CLAUDE_AUTH_BASE fails closed on refresh with InvalidOAuthEndpoint.
    try writeSeed(alloc, io, apath, "claude-old", "claude-rt-1", expired, "acct-old", dev_id);
    try env_map.put("HANDZ_CLAUDE_AUTH_BASE", "http://evil.example");
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.claudeResolvedCreds(true));

    // 9. Race-free logoutClaude succeeds even if refresh_token rotated concurrently on disk.
    try writeSeed(alloc, io, apath, "claude-at-a", "claude-rt-a", now_s + 3600, "acct-a", dev_id);
    {
        // Hold auth.lock while rotating refresh_token, then release so logoutClaude observes rotated token under lock.
        const lp = try st.lockPath(alloc);
        defer alloc.free(lp);
        var lk = try store.FileLock.acquire(io, lp);
        const RotateTask = struct {
            io: Io,
            alloc: Allocator,
            apath: []const u8,
            lk: *store.FileLock,
            exp: i64,
            dev: []const u8,
            fn run(ctx: *@This()) !void {
                ctx.io.sleep(.fromMilliseconds(20), .awake) catch {};
                try writeSeed(ctx.alloc, ctx.io, ctx.apath, "claude-at-b", "claude-rt-b", ctx.exp, "acct-a", ctx.dev);
                ctx.lk.release();
            }
        };
        var rctx = RotateTask{ .io = io, .alloc = alloc, .apath = apath, .lk = &lk, .exp = now_s + 3600, .dev = dev_id };
        var fut = try io.concurrent(RotateTask.run, .{&rctx});
        const removed = try st.logoutClaude();
        try fut.await(io);
        try std.testing.expect(removed);
        try std.testing.expect(!st.hasClaudeLogin());
        const saved = (try st.getSavedApiKey("ANTHROPIC_API_KEY")).?;
        defer alloc.free(saved);
        try std.testing.expectEqualStrings("sk-keep", saved);
    }
}
