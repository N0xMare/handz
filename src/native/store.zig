const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const prompt_mod = core.prompt;
const pmod = core.providers.mod;

pub const Value = json_util.Value;

pub const ServicePreset = struct {
    name: []const u8,
    label: []const u8,
    provider: pmod.ProviderKind,
    api_key_env: []const u8,
    api_base: []const u8,
    default_model: []const u8,
};

/// Native supported cloud provider presets (ChatGPT OAuth handled separately in `auth.zig`).
pub const SERVICE_PRESETS = [_]ServicePreset{
    .{
        .name = "openai",
        .label = "OpenAI",
        .provider = .openai_responses,
        .api_key_env = "OPENAI_API_KEY",
        .api_base = "https://api.openai.com/v1",
        .default_model = "gpt-6.1-sol",
    },
    .{
        .name = "anthropic",
        .label = "Anthropic",
        .provider = .anthropic,
        .api_key_env = "ANTHROPIC_API_KEY",
        .api_base = "https://api.anthropic.com",
        .default_model = "claude-opus-5-5",
    },
    .{
        .name = "openrouter",
        .label = "OpenRouter",
        .provider = .openai_chat,
        .api_key_env = "OPENROUTER_API_KEY",
        .api_base = "https://openrouter.ai/api/v1",
        .default_model = "anthropic/claude-opus-5.5",
    },
    .{
        .name = "gemini",
        .label = "Google Gemini",
        .provider = .openai_chat,
        .api_key_env = "GEMINI_API_KEY",
        .api_base = "https://generativelanguage.googleapis.com/v1beta/openai",
        .default_model = "gemini-4-neon",
    },
    .{
        .name = "cerebras",
        .label = "Cerebras",
        .provider = .openai_chat,
        .api_key_env = "CEREBRAS_API_KEY",
        .api_base = "https://api.cerebras.ai/v1",
        .default_model = "qwen-3.8-27b",
    },
};

pub fn findServicePreset(name: []const u8) ?ServicePreset {
    for (SERVICE_PRESETS) |p| {
        if (std.ascii.eqlIgnoreCase(p.name, name)) return p;
    }
    return null;
}

/// Isolated handz home directory: `$HANDZ_HOME` or `$HOME/.handz`.
pub fn homeDir(allocator: Allocator, environ_map: ?*const std.process.Environ.Map) ![]u8 {
    if (environ_map) |em| {
        if (em.get("HANDZ_HOME")) |v| {
            if (v.len > 0) return allocator.dupe(u8, v);
        }
        if (em.get("HOME")) |h| {
            if (h.len > 0) return std.fmt.allocPrint(allocator, "{s}/.handz", .{std.mem.trimEnd(u8, h, "/")});
        }
    }
    return allocator.dupe(u8, "/tmp/.handz");
}

pub fn sessionsDir(allocator: Allocator, home: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/sessions", .{std.mem.trimEnd(u8, home, "/")});
}

/// Exact FreeHand `calltrace.trace_dir(root)` rule: sibling outside the session tree.
/// `<home>/sessions/<id>` -> `<home>/trace/<id>`, otherwise `<parent>/.<name>.trace`.
pub fn traceDir(allocator: Allocator, session_dir: []const u8) ![]u8 {
    const clean = std.mem.trimEnd(u8, session_dir, "/");
    const name = std.fs.path.basename(clean);
    const parent = std.fs.path.dirname(clean) orelse ".";
    if (std.mem.eql(u8, std.fs.path.basename(parent), "sessions")) {
        const grandparent = std.fs.path.dirname(parent) orelse ".";
        return std.fmt.allocPrint(allocator, "{s}/trace/{s}", .{ grandparent, name });
    }
    return std.fmt.allocPrint(allocator, "{s}/.{s}.trace", .{ parent, name });
}

pub fn ensureDir(io: Io, path: []const u8) !void {
    if (path.len == 0) return;
    if (Io.Dir.cwd().openDir(io, path, .{})) |d| {
        d.close(io);
        return;
    } else |_| {}
    try Io.Dir.cwd().createDirPath(io, path);
}

pub fn fileExists(io: Io, path: []const u8) bool {
    const f = openFileAuto(io, path, .{ .mode = .read_only }) catch return false;
    f.close(io);
    return true;
}

pub fn openFileAuto(io: Io, path: []const u8, flags: Io.Dir.OpenFileOptions) !Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return Io.Dir.openFileAbsolute(io, path, flags);
    }
    return Io.Dir.cwd().openFile(io, path, flags);
}

pub fn createFileAuto(io: Io, path: []const u8, flags: Io.Dir.CreateFileOptions) !Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return Io.Dir.createFileAbsolute(io, path, flags);
    }
    return Io.Dir.cwd().createFile(io, path, flags);
}

pub fn readFileAllocAuto(allocator: Allocator, io: Io, path: []const u8, max_bytes: usize) ![]u8 {
    const f = try openFileAuto(io, path, .{ .mode = .read_only });
    defer f.close(io);
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var tmp: [8192]u8 = undefined;
    while (true) {
        var slices = [_][]u8{&tmp};
        const n = f.readStreaming(io, &slices) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        if (n == 0) break;
        if (buf.items.len + n > max_bytes) return error.StreamTooLong;
        try buf.appendSlice(allocator, tmp[0..n]);
    }
    return buf.toOwnedSlice(allocator);
}

pub const PersistMode = enum {
    durable,
    fast,
    ephemeral,

    pub fn fromString(s: []const u8) PersistMode {
        if (std.ascii.eqlIgnoreCase(s, "fast")) return .fast;
        if (std.ascii.eqlIgnoreCase(s, "ephemeral")) return .ephemeral;
        return .durable;
    }

    pub fn toString(self: PersistMode) []const u8 {
        return switch (self) {
            .durable => "durable",
            .fast => "fast",
            .ephemeral => "ephemeral",
        };
    }
};

pub const FileStatSig = struct {
    inode: u64,
    size: u64,
    mtime_ns: i96,
    ctime_ns: i96,

    pub fn eql(a: FileStatSig, b: FileStatSig) bool {
        return a.inode == b.inode and
            a.size == b.size and
            a.mtime_ns == b.mtime_ns and
            a.ctime_ns == b.ctime_ns;
    }
};

pub fn statFileSig(io: Io, path: []const u8) ?FileStatSig {
    const f = openFileAuto(io, path, .{ .mode = .read_only }) catch return null;
    defer f.close(io);
    const st = f.stat(io) catch return null;
    return .{
        .inode = @intCast(st.inode),
        .size = st.size,
        .mtime_ns = st.mtime.nanoseconds,
        .ctime_ns = st.ctime.nanoseconds,
    };
}

fn isPosixFs() bool {
    return builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;
}

fn writeAllFd(fd: std.posix.fd_t, data: []const u8) !void {
    var written: usize = 0;
    while (written < data.len) {
        const rc = std.posix.system.write(fd, data[written..].ptr, data.len - written);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) return error.WriteFailed;
                written += n;
            },
            .INTR => continue,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .FBIG => return error.FileTooBig,
            .PIPE => return error.BrokenPipe,
            .BADF => return error.NotOpenForWriting,
            .IO => return error.InputOutput,
            .ACCES => return error.AccessDenied,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

/// Reusable append-only file handle opened with kernel `O_APPEND` on POSIX so external
/// truncation or concurrent appends never leave sparse NUL-padded gaps or overwrite data.
pub const AppendHandle = struct {
    file: ?Io.File = null,
    pos: u64 = 0,

    pub fn open(io: Io, path: []const u8) !AppendHandle {
        if (std.fs.path.dirname(path)) |parent| {
            try ensureDir(io, parent);
        }
        if (comptime isPosixFs()) {
            const fd = try std.posix.openat(
                std.posix.AT.FDCWD,
                path,
                .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true },
                0o666,
            );
            return .{
                .file = .{
                    .handle = fd,
                    .flags = .{ .nonblocking = false },
                },
                .pos = 0,
            };
        }
        const f = try createFileAuto(io, path, .{ .truncate = false, .read = false });
        errdefer f.close(io);
        const st = f.stat(io) catch null;
        const pos: u64 = if (st) |s| s.size else 0;
        return .{
            .file = f,
            .pos = pos,
        };
    }

    pub fn append(self: *AppendHandle, io: Io, data: []const u8) !void {
        if (data.len == 0) return;
        const f = self.file orelse return error.NotOpenForWriting;
        if (comptime isPosixFs()) {
            try writeAllFd(f.handle, data);
            return;
        }
        try f.writePositionalAll(io, data, self.pos);
        self.pos += data.len;
    }

    pub fn close(self: *AppendHandle, io: Io) void {
        if (self.file) |f| {
            f.close(io);
            self.file = null;
        }
        self.pos = 0;
    }
};

/// Atomic file write (`tmp` -> write -> optional `sync` -> `rename`), optionally enforcing `0600` permissions.
pub fn writeFileAtomicOpts(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    data: []const u8,
    private: bool,
    do_fsync: bool,
) !void {
    if (std.fs.path.dirname(path)) |parent| {
        try ensureDir(io, parent);
    }
    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.{s}.tmp", .{ path, &rand_hex });
    defer allocator.free(tmp_path);

    {
        const f = try createFileAuto(io, tmp_path, .{
            .truncate = true,
            .permissions = if (private) Io.File.Permissions.fromMode(0o600) else .default_file,
        });
        errdefer {
            f.close(io);
            deleteFileAuto(io, tmp_path);
        }
        try f.writeStreamingAll(io, data);
        if (do_fsync) {
            f.sync(io) catch {};
        }
        if (private) {
            f.setPermissions(io, Io.File.Permissions.fromMode(0o600)) catch {};
        }
        f.close(io);
    }

    renameAuto(io, tmp_path, path) catch |err| {
        deleteFileAuto(io, tmp_path);
        return err;
    };
}

/// Atomic file write (`tmp` -> write -> `sync` -> `rename`), optionally enforcing `0600` permissions.
pub fn writeFileAtomic(allocator: Allocator, io: Io, path: []const u8, data: []const u8, private: bool) !void {
    return writeFileAtomicOpts(allocator, io, path, data, private, true);
}

pub fn appendFile(io: Io, path: []const u8, data: []const u8) !void {
    if (data.len == 0) return;
    var ah = try AppendHandle.open(io, path);
    defer ah.close(io);
    try ah.append(io, data);
}

pub fn renameAuto(io: Io, old_path: []const u8, new_path: []const u8) !void {
    if (std.fs.path.isAbsolute(old_path) and std.fs.path.isAbsolute(new_path)) {
        try Io.Dir.renameAbsolute(old_path, new_path, io);
    } else {
        try Io.Dir.rename(Io.Dir.cwd(), old_path, Io.Dir.cwd(), new_path, io);
    }
}

pub fn deleteFileAuto(io: Io, path: []const u8) void {
    if (std.fs.path.isAbsolute(path)) {
        Io.Dir.deleteFileAbsolute(io, path) catch {};
    } else {
        Io.Dir.cwd().deleteFile(io, path) catch {};
    }
}

pub fn deleteTreeAuto(io: Io, path: []const u8) void {
    if (std.fs.path.isAbsolute(path)) {
        if (std.fs.path.dirname(path)) |parent| {
            var dir = Io.Dir.openDirAbsolute(io, parent, .{}) catch return;
            defer dir.close(io);
            dir.deleteTree(io, std.fs.path.basename(path)) catch {};
        }
    } else {
        Io.Dir.cwd().deleteTree(io, path) catch {};
    }
}

/// Non-blocking advisory lock on `<session>/.state/session.lock`.
pub const SessionLock = struct {
    file: Io.File,
    io: Io,

    pub fn acquire(allocator: Allocator, io: Io, session_dir: []const u8) !SessionLock {
        const state_dir = try std.fmt.allocPrint(allocator, "{s}/.state", .{session_dir});
        defer allocator.free(state_dir);
        try ensureDir(io, state_dir);

        const lock_path = try std.fmt.allocPrint(allocator, "{s}/session.lock", .{state_dir});
        defer allocator.free(lock_path);

        const f = try createFileAuto(io, lock_path, .{ .truncate = false, .read = true });
        errdefer f.close(io);

        const locked = f.tryLock(io, .exclusive) catch return error.SessionBusy;
        if (!locked) return error.SessionBusy;
        return .{ .file = f, .io = io };
    }

    pub fn release(self: *SessionLock) void {
        self.file.unlock(self.io);
        self.file.close(self.io);
    }
};

/// Blocking advisory lock on `<home>/<lock_name>` (e.g., `config.lock`, `auth.lock`).
pub const FileLock = struct {
    file: Io.File,
    io: Io,

    pub fn acquire(io: Io, lock_path: []const u8) !FileLock {
        if (std.fs.path.dirname(lock_path)) |parent| {
            try ensureDir(io, parent);
        }
        const f = try createFileAuto(io, lock_path, .{
            .truncate = false,
            .read = true,
            .permissions = Io.File.Permissions.fromMode(0o600),
        });
        errdefer f.close(io);
        try f.lock(io, .exclusive);
        return .{ .file = f, .io = io };
    }

    pub fn release(self: *FileLock) void {
        self.file.unlock(self.io);
        self.file.close(self.io);
    }
};

pub fn nowMs(io: Io) i64 {
    return Io.Clock.real.now(io).toMilliseconds();
}

pub fn generateSessionId(allocator: Allocator, io: Io) ![]u8 {
    const epoch_s: u64 = @intCast(@max(@as(i64, 0), @divFloor(nowMs(io), 1000)));
    const date = epochToYmdHms(epoch_s);
    var rand_bytes: [3]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    return std.fmt.allocPrint(allocator, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{s}", .{
        date.year, date.month, date.day, date.hour, date.min, date.sec, &hex,
    });
}

pub fn generateUuidHex32(io: Io) [32]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0F) | 0x40; // v4
    bytes[8] = (bytes[8] & 0x3F) | 0x80; // variant 1
    return std.fmt.bytesToHex(bytes, .lower);
}

pub const YmdHms = struct {
    year: u32,
    month: u32,
    day: u32,
    hour: u32,
    min: u32,
    sec: u32,
};

pub fn epochToYmdHms(epoch_s: u64) YmdHms {
    const secs_of_day = epoch_s % 86400;
    const z: i64 = @as(i64, @intCast(epoch_s / 86400)) + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u32 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u32 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    const year: u32 = @intCast(y + @as(i64, if (m <= 2) 1 else 0));
    return .{
        .year = year,
        .month = m,
        .day = d,
        .hour = @intCast(secs_of_day / 3600),
        .min = @intCast((secs_of_day % 3600) / 60),
        .sec = @intCast(secs_of_day % 60),
    };
}

pub fn todayYmd(allocator: Allocator, io: Io) ![]u8 {
    const epoch_s: u64 = @intCast(@max(@as(i64, 0), @divFloor(nowMs(io), 1000)));
    const d = epochToYmdHms(epoch_s);
    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}", .{ d.year, d.month, d.day });
}

// ---- Global settings (`~/.handz/config.json`) ----

pub fn settingsPath(allocator: Allocator, home: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/config.json", .{std.mem.trimEnd(u8, home, "/")});
}

pub fn loadSettingsRaw(allocator: Allocator, io: Io, home: []const u8) !?[]u8 {
    const path = try settingsPath(allocator, home);
    defer allocator.free(path);
    return readFileAllocAuto(allocator, io, path, 4 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
}

pub fn saveSetting(allocator: Allocator, io: Io, home: []const u8, key: []const u8, val: Value) !void {
    const lock_path = try std.fmt.allocPrint(allocator, "{s}/config.lock", .{home});
    defer allocator.free(lock_path);
    var lk = try FileLock.acquire(io, lock_path);
    defer lk.release();

    const path = try settingsPath(allocator, home);
    defer allocator.free(path);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var obj: json_util.ObjectMap = .empty;
    if (try loadSettingsRaw(aa, io, home)) |raw| {
        const parsed = try json_util.parseLeaky(aa, raw);
        if (parsed == .object) obj = parsed.object;
    }
    try json_util.putValue(aa, &obj, key, try json_util.clone(aa, val));
    const encoded = try json_util.stringifyPretty(aa, Value{ .object = obj });
    const with_nl = try std.fmt.allocPrint(aa, "{s}\n", .{encoded});
    try writeFileAtomic(allocator, io, path, with_nl, false);
}

// ---- Project Context & Skills Discovery (STRICTLY AGENTS.md ONLY — NEVER CLAUDE.md) ----

pub fn gitRoot(allocator: Allocator, io: Io, cwd: []const u8) ?[]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "git", "-c", "core.fsmonitor=false", "rev-parse", "--show-toplevel" },
        .cwd = .{ .path = cwd },
    }) catch return null;
    defer allocator.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code != 0) {
            allocator.free(res.stdout);
            return null;
        },
        else => {
            allocator.free(res.stdout);
            return null;
        },
    }
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (trimmed.len == 0) {
        allocator.free(res.stdout);
        return null;
    }
    const dup = allocator.dupe(u8, trimmed) catch {
        allocator.free(res.stdout);
        return null;
    };
    allocator.free(res.stdout);
    return dup;
}

/// Discovers `AGENTS.md` files from git root down to `cwd` (outermost first). Never reads `CLAUDE.md`.
pub fn findProjectAgentsFiles(allocator: Allocator, io: Io, cwd: []const u8, git_root_opt: ?[]const u8) ![][]u8 {
    const root = git_root_opt orelse cwd;
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(allocator);

    var cur: []const u8 = std.mem.trimEnd(u8, cwd, "/");
    const root_clean = std.mem.trimEnd(u8, root, "/");
    while (true) {
        try dirs.append(allocator, cur);
        if (std.mem.eql(u8, cur, root_clean)) break;
        const parent = std.fs.path.dirname(cur) orelse break;
        const parent_clean = std.mem.trimEnd(u8, parent, "/");
        if (parent_clean.len == cur.len) break;
        if (!std.mem.startsWith(u8, parent_clean, root_clean)) break;
        cur = parent_clean;
    }

    var found: std.ArrayList([]u8) = .empty;
    errdefer {
        for (found.items) |p| allocator.free(p);
        found.deinit(allocator);
    }

    var idx = dirs.items.len;
    while (idx > 0) {
        idx -= 1;
        const candidate = try std.fmt.allocPrint(allocator, "{s}/AGENTS.md", .{dirs.items[idx]});
        if (fileExists(io, candidate)) {
            try found.append(allocator, candidate);
        } else {
            allocator.free(candidate);
        }
    }
    return found.toOwnedSlice(allocator);
}

pub const OwnedSkill = struct {
    name: []u8,
    description: []u8,
    path: []u8,

    pub fn deinit(self: *OwnedSkill, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        allocator.free(self.path);
    }
};

pub fn discoverSkills(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    cwd: []const u8,
    git_root_opt: ?[]const u8,
    include_project: bool,
) ![]OwnedSkill {
    var roots: std.ArrayList([]u8) = .empty;
    defer {
        for (roots.items) |r| allocator.free(r);
        roots.deinit(allocator);
    }

    try roots.append(allocator, try std.fmt.allocPrint(allocator, "{s}/skills", .{std.mem.trimEnd(u8, home, "/")}));
    if (include_project) {
        if (git_root_opt) |gr| {
            try roots.append(allocator, try std.fmt.allocPrint(allocator, "{s}/.agents/skills", .{gr}));
            try roots.append(allocator, try std.fmt.allocPrint(allocator, "{s}/.handz/skills", .{gr}));
        }
        if (git_root_opt == null or !std.mem.eql(u8, git_root_opt.?, cwd)) {
            try roots.append(allocator, try std.fmt.allocPrint(allocator, "{s}/.agents/skills", .{cwd}));
            try roots.append(allocator, try std.fmt.allocPrint(allocator, "{s}/.handz/skills", .{cwd}));
        }
    }

    var map = std.StringHashMap(OwnedSkill).init(allocator);
    defer {
        var it = map.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            e.value_ptr.deinit(allocator);
        }
        map.deinit();
    }

    var order: std.ArrayList([]const u8) = .empty;
    defer order.deinit(allocator);

    for (roots.items) |root_path| {
        var dir = if (std.fs.path.isAbsolute(root_path))
            Io.Dir.openDirAbsolute(io, root_path, .{ .iterate = true }) catch continue
        else
            Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);

        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| allocator.free(n);
            names.deinit(allocator);
        }
        var it = dir.iterate();
        while (it.next(io) catch null) |ent| {
            if (ent.kind == .directory or ent.kind == .sym_link) {
                try names.append(allocator, try allocator.dupe(u8, ent.name));
            }
        }
        std.mem.sort([]u8, names.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);

        for (names.items) |dname| {
            const skill_path = try std.fmt.allocPrint(allocator, "{s}/{s}/SKILL.md", .{ root_path, dname });
            defer allocator.free(skill_path);
            const content = readFileAllocAuto(allocator, io, skill_path, 16 * 1024) catch continue;
            defer allocator.free(content);
            var fm = try prompt_mod.parseFrontMatter(allocator, content[0..@min(content.len, 8000)]);
            defer fm.deinit(allocator);

            const name = if (fm.name != null and fm.name.?.len > 0) fm.name.? else dname;
            const desc_raw = fm.description orelse "";
            const desc = desc_raw[0..@min(desc_raw.len, 500)];

            if (map.getPtr(name)) |existing| {
                const new_desc = try allocator.dupe(u8, desc);
                errdefer allocator.free(new_desc);
                const new_path = try allocator.dupe(u8, skill_path);
                allocator.free(existing.description);
                allocator.free(existing.path);
                existing.description = new_desc;
                existing.path = new_path;
            } else {
                const k = try allocator.dupe(u8, name);
                try map.put(k, .{
                    .name = try allocator.dupe(u8, name),
                    .description = try allocator.dupe(u8, desc),
                    .path = try allocator.dupe(u8, skill_path),
                });
                try order.append(allocator, k);
            }
        }
    }

    var out: std.ArrayList(OwnedSkill) = .empty;
    errdefer {
        for (out.items) |*s| s.deinit(allocator);
        out.deinit(allocator);
    }
    for (order.items) |k| {
        if (map.get(k)) |sk| {
            try out.append(allocator, .{
                .name = try allocator.dupe(u8, sk.name),
                .description = try allocator.dupe(u8, sk.description),
                .path = try allocator.dupe(u8, sk.path),
            });
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn buildContextBlockForCwd(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    cwd: []const u8,
    shell_mode: prompt_mod.ShellMode,
    include_project: bool,
    environ_map: ?*const std.process.Environ.Map,
    mcp_server_names: []const []const u8,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const gr = gitRoot(aa, io, cwd);
    const date_ymd = try todayYmd(aa, io);
    const shell_env = if (environ_map) |em| (em.get("SHELL") orelse "sh") else "sh";
    const shell_name = std.fs.path.basename(shell_env);

    const os_name = switch (builtin.os.tag) {
        .macos => "macOS",
        .linux => "Linux",
        .freebsd => "FreeBSD",
        else => @tagName(builtin.os.tag),
    };
    const arch_name = @tagName(builtin.cpu.arch);

    var user_instr: ?prompt_mod.InstructionFile = null;
    const user_agents_path = try std.fmt.allocPrint(aa, "{s}/AGENTS.md", .{std.mem.trimEnd(u8, home, "/")});
    if (readFileAllocAuto(aa, io, user_agents_path, 512 * 1024)) |content| {
        user_instr = .{ .path = user_agents_path, .content = content };
    } else |_| {}

    var proj_list: std.ArrayList(prompt_mod.InstructionFile) = .empty;
    if (include_project) {
        const pfiles = try findProjectAgentsFiles(aa, io, cwd, gr);
        for (pfiles) |pf| {
            if (readFileAllocAuto(aa, io, pf, 512 * 1024)) |content| {
                try proj_list.append(aa, .{ .path = pf, .content = content });
            } else |_| {}
        }
    }

    const owned_skills = try discoverSkills(aa, io, home, cwd, gr, include_project);
    var skill_entries: std.ArrayList(prompt_mod.SkillEntry) = .empty;
    for (owned_skills) |sk| {
        try skill_entries.append(aa, .{
            .name = sk.name,
            .description = sk.description,
            .path = sk.path,
        });
    }

    return prompt_mod.buildContextBlock(allocator, .{
        .cwd = cwd,
        .os_name = os_name,
        .arch = arch_name,
        .shell_name = shell_name,
        .shell_mode = shell_mode,
        .date_ymd = date_ymd,
        .git_root = gr,
        .user_instructions = user_instr,
        .project_instructions = proj_list.items,
        .skills = skill_entries.items,
        .mcp_servers = mcp_server_names,
        .mcp_command = "hz mcp",
    });
}

// ---- Session Directory Lifecycle ----

pub const SessionMetaSummary = struct {
    id: []u8,
    path: []u8,
    cwd: []u8,
    created: []u8,
    title: []u8,
    model: []u8,
    provider: []u8,
    turns: u64 = 0,
    model_calls: u64 = 0,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cost_usd: f64 = 0.0,
    updated_s: i64 = 0,

    pub fn deinit(self: *SessionMetaSummary, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.path);
        allocator.free(self.cwd);
        allocator.free(self.created);
        allocator.free(self.title);
        allocator.free(self.model);
        allocator.free(self.provider);
    }
};

pub fn createSessionDir(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    cwd: []const u8,
    interactive: bool,
    config_json: []const u8,
) ![]u8 {
    const sid = try generateSessionId(allocator, io);
    defer allocator.free(sid);

    const sroot = try sessionsDir(allocator, home);
    defer allocator.free(sroot);

    const sdir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ sroot, sid });
    errdefer allocator.free(sdir);

    try ensureDir(io, sdir);
    const log_dir = try std.fmt.allocPrint(allocator, "{s}/log/outputs", .{sdir});
    defer allocator.free(log_dir);
    try ensureDir(io, log_dir);
    const state_dir = try std.fmt.allocPrint(allocator, "{s}/.state", .{sdir});
    defer allocator.free(state_dir);
    try ensureDir(io, state_dir);

    // prompt.md
    const prompt_path = try std.fmt.allocPrint(allocator, "{s}/prompt.md", .{sdir});
    defer allocator.free(prompt_path);
    const prompt_text = if (interactive)
        try std.fmt.allocPrint(allocator, "{s}{s}", .{ prompt_mod.PROMPT_MD, prompt_mod.INTERACTIVE_NOTE })
    else
        try allocator.dupe(u8, prompt_mod.PROMPT_MD);
    defer allocator.free(prompt_text);
    try writeFileAtomic(allocator, io, prompt_path, prompt_text, false);

    // config.json
    const cfg_path = try std.fmt.allocPrint(allocator, "{s}/config.json", .{sdir});
    defer allocator.free(cfg_path);
    try writeFileAtomic(allocator, io, cfg_path, config_json, false);

    // session.json
    const created = try todayYmd(allocator, io);
    defer allocator.free(created);
    var aa = std.heap.ArenaAllocator.init(allocator);
    defer aa.deinit();
    var info_obj: json_util.ObjectMap = .empty;
    try json_util.putString(aa.allocator(), &info_obj, "id", sid);
    try json_util.putString(aa.allocator(), &info_obj, "cwd", cwd);
    try json_util.putString(aa.allocator(), &info_obj, "created", created);
    try json_util.putBool(aa.allocator(), &info_obj, "interactive", interactive);
    const info_str = try json_util.stringifyPretty(aa.allocator(), Value{ .object = info_obj });
    const info_nl = try std.fmt.allocPrint(aa.allocator(), "{s}\n", .{info_str});
    const info_path = try std.fmt.allocPrint(allocator, "{s}/session.json", .{sdir});
    defer allocator.free(info_path);
    try writeFileAtomic(allocator, io, info_path, info_nl, false);

    return sdir;
}

pub fn listSessions(allocator: Allocator, io: Io, home: []const u8, filter_cwd: ?[]const u8) ![]SessionMetaSummary {
    const sroot = try sessionsDir(allocator, home);
    defer allocator.free(sroot);

    var dir = (if (std.fs.path.isAbsolute(sroot))
        Io.Dir.openDirAbsolute(io, sroot, .{ .iterate = true })
    else
        Io.Dir.cwd().openDir(io, sroot, .{ .iterate = true })) catch return allocator.alloc(SessionMetaSummary, 0);
    defer dir.close(io);

    var out: std.ArrayList(SessionMetaSummary) = .empty;
    errdefer {
        for (out.items) |*s| s.deinit(allocator);
        out.deinit(allocator);
    }

    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .directory) continue;
        const sdir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ sroot, ent.name });
        defer allocator.free(sdir);
        const sjson_path = try std.fmt.allocPrint(allocator, "{s}/session.json", .{sdir});
        defer allocator.free(sjson_path);
        const sraw = readFileAllocAuto(allocator, io, sjson_path, 256 * 1024) catch continue;
        defer allocator.free(sraw);

        var sp = json_util.parse(allocator, sraw) catch continue;
        defer sp.deinit();
        if (sp.value != .object) continue;

        const cwd_val = json_util.getString(sp.value, "cwd") orelse "";
        if (filter_cwd) |fc| {
            if (!std.mem.eql(u8, cwd_val, fc)) continue;
        }

        var summary = SessionMetaSummary{
            .id = try allocator.dupe(u8, ent.name),
            .path = try allocator.dupe(u8, sdir),
            .cwd = try allocator.dupe(u8, cwd_val),
            .created = try allocator.dupe(u8, json_util.getString(sp.value, "created") orelse ""),
            .title = try allocator.dupe(u8, json_util.getString(sp.value, "title") orelse ""),
            .model = try allocator.dupe(u8, ""),
            .provider = try allocator.dupe(u8, ""),
        };

        // Read config.json for model/provider
        const cfg_path = try std.fmt.allocPrint(allocator, "{s}/config.json", .{sdir});
        defer allocator.free(cfg_path);
        if (readFileAllocAuto(allocator, io, cfg_path, 256 * 1024)) |craw| {
            defer allocator.free(craw);
            if (json_util.parse(allocator, craw)) |cp_val| {
                var cp = cp_val;
                defer cp.deinit();
                if (json_util.getString(cp.value, "model")) |m| {
                    allocator.free(summary.model);
                    summary.model = try allocator.dupe(u8, m);
                }
                if (json_util.getString(cp.value, "provider")) |pr| {
                    allocator.free(summary.provider);
                    summary.provider = try allocator.dupe(u8, pr);
                }
            } else |_| {}
        } else |_| {}

        // Read .state/meta.json for turns/usage/mtime
        const meta_path = try std.fmt.allocPrint(allocator, "{s}/.state/meta.json", .{sdir});
        defer allocator.free(meta_path);
        if (openFileAuto(io, meta_path, .{ .mode = .read_only })) |mf| {
            if (mf.stat(io)) |st| {
                summary.updated_s = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
            } else |_| {}
            mf.close(io);
            if (readFileAllocAuto(allocator, io, meta_path, 256 * 1024)) |mraw| {
                defer allocator.free(mraw);
                if (json_util.parse(allocator, mraw)) |mp_val| {
                    var mp = mp_val;
                    defer mp.deinit();
                    summary.turns = @intCast(@max(0, json_util.getInt(mp.value, "turn") orelse 0));
                    summary.model_calls = @intCast(@max(0, json_util.getInt(mp.value, "model_calls") orelse 0));
                    summary.input_tokens = @intCast(@max(0, json_util.getInt(mp.value, "input_tokens") orelse 0));
                    summary.output_tokens = @intCast(@max(0, json_util.getInt(mp.value, "output_tokens") orelse 0));
                    summary.cost_usd = json_util.getFloat(mp.value, "cost_usd") orelse 0.0;
                } else |_| {}
            } else |_| {}
        } else |_| {}

        try out.append(allocator, summary);
    }

    // Sort newest first (updated_s descending, tie-break by id descending)
    std.mem.sort(SessionMetaSummary, out.items, {}, struct {
        fn gt(_: void, a: SessionMetaSummary, b: SessionMetaSummary) bool {
            if (a.updated_s != b.updated_s) return a.updated_s > b.updated_s;
            return std.mem.order(u8, a.id, b.id) == .gt;
        }
    }.gt);

    return out.toOwnedSlice(allocator);
}

pub fn findSessionByPrefix(allocator: Allocator, io: Io, home: []const u8, prefix: []const u8) !?[]u8 {
    const sroot = try sessionsDir(allocator, home);
    defer allocator.free(sroot);

    var dir = (if (std.fs.path.isAbsolute(sroot))
        Io.Dir.openDirAbsolute(io, sroot, .{ .iterate = true })
    else
        Io.Dir.cwd().openDir(io, sroot, .{ .iterate = true })) catch return null;
    defer dir.close(io);

    var match: ?[]u8 = null;
    var count: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .directory) continue;
        if (std.mem.startsWith(u8, ent.name, prefix)) {
            count += 1;
            if (count == 1) {
                match = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ sroot, ent.name });
            } else {
                if (match) |m| allocator.free(m);
                return null; // ambiguous
            }
        }
    }
    return match;
}

pub fn forkSession(allocator: Allocator, io: Io, home: []const u8, src_dir: []const u8) ![]u8 {
    const cfg_src = try std.fmt.allocPrint(allocator, "{s}/config.json", .{src_dir});
    defer allocator.free(cfg_src);
    const cfg_raw = try readFileAllocAuto(allocator, io, cfg_src, 1024 * 1024);
    defer allocator.free(cfg_raw);

    const sj_src = try std.fmt.allocPrint(allocator, "{s}/session.json", .{src_dir});
    defer allocator.free(sj_src);
    var cwd_buf: []const u8 = ".";
    var interactive = false;
    var sj_parsed: ?std.json.Parsed(Value) = null;
    defer if (sj_parsed) |*p| p.deinit();
    if (readFileAllocAuto(allocator, io, sj_src, 256 * 1024)) |raw| {
        defer allocator.free(raw);
        if (json_util.parse(allocator, raw)) |p| {
            sj_parsed = p;
            cwd_buf = json_util.getString(p.value, "cwd") orelse ".";
            interactive = json_util.getBool(p.value, "interactive") orelse false;
        } else |_| {}
    } else |_| {}

    const new_dir = try createSessionDir(allocator, io, home, cwd_buf, interactive, cfg_raw);
    errdefer allocator.free(new_dir);

    const copy_files = [_][]const u8{
        "prompt.md",
        "transcript.json",
        ".state/meta.json",
        ".state/transcript.last_good.json",
        "log/journal.jsonl",
    };
    for (copy_files) |rel| {
        const sp = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ src_dir, rel });
        defer allocator.free(sp);
        const dp = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ new_dir, rel });
        defer allocator.free(dp);
        if (readFileAllocAuto(allocator, io, sp, 64 * 1024 * 1024)) |bytes| {
            defer allocator.free(bytes);
            try writeFileAtomic(allocator, io, dp, bytes, false);
        } else |_| {}
    }
    return new_dir;
}

pub fn removeSession(allocator: Allocator, io: Io, session_dir: []const u8) !void {
    const tdir = try traceDir(allocator, session_dir);
    defer allocator.free(tdir);
    deleteTreeAuto(io, session_dir);
    deleteTreeAuto(io, tdir);
}

/// Anthropic local image path materialization hook (`materialize_images` on wire).
pub const ImageLoaderCtx = struct {
    io: Io,
    workdir: []const u8,
};

pub fn loadImageForAnthropic(ctx_ptr: *anyopaque, allocator: Allocator, raw_path: []const u8) pmod.ImageLoadResult {
    const ctx: *const ImageLoaderCtx = @ptrCast(@alignCast(ctx_ptr));
    if (raw_path.len == 0) return .{ .unavailable = "missing or invalid source and no local image path." };
    if (std.mem.indexOfScalar(u8, raw_path, 0) != null) return .{ .unavailable = "local image path contains a NUL byte." };

    const full_path = if (std.fs.path.isAbsolute(raw_path))
        allocator.dupe(u8, raw_path) catch return .{ .unavailable = "out of memory" }
    else
        std.fmt.allocPrint(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, ctx.workdir, "/"), raw_path }) catch return .{ .unavailable = "out of memory" };

    const f = openFileAuto(ctx.io, full_path, .{ .mode = .read_only }) catch {
        return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or could not be opened.", .{raw_path}) catch "unreadable image" };
    };
    defer f.close(ctx.io);

    const st = f.stat(ctx.io) catch return .{ .unavailable = "could not stat local image" };
    if (st.kind != .file) {
        return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or is not a regular file.", .{raw_path}) catch "not a regular file" };
    }

    const bytes = readFileAllocAuto(allocator, ctx.io, full_path, 32 * 1024 * 1024) catch {
        return .{ .unavailable = "could not read image file" };
    };
    const mime = core.transcript.imageMime(bytes) orelse {
        return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' is not a supported PNG, JPEG, GIF or WEBP image.", .{raw_path}) catch "unsupported image" };
    };
    const enc_len = std.base64.standard.Encoder.calcSize(bytes.len);
    const b64 = allocator.alloc(u8, enc_len) catch return .{ .unavailable = "out of memory" };
    _ = std.base64.standard.Encoder.encode(b64, bytes);
    return .{ .ok = .{ .media_type = mime, .base64_data = b64 } };
}

test "store traceDir, atomic write, AGENTS.md-only discovery (ignoring CLAUDE.md), and session lock" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const td1 = try traceDir(gpa, "/home/u/.handz/sessions/20261205-120000-abcdef");
    defer gpa.free(td1);
    try std.testing.expectEqualStrings("/home/u/.handz/trace/20261205-120000-abcdef", td1);

    const td2 = try traceDir(gpa, "/tmp/custom-run");
    defer gpa.free(td2);
    try std.testing.expectEqualStrings("/tmp/.custom-run.trace", td2);

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-store-test-{s}", .{&rh});
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const sub = try std.fmt.allocPrint(gpa, "{s}/repo/sub", .{tmp_root});
    defer gpa.free(sub);
    try ensureDir(io, sub);

    const agents_path = try std.fmt.allocPrint(gpa, "{s}/repo/AGENTS.md", .{tmp_root});
    defer gpa.free(agents_path);
    try writeFileAtomic(gpa, io, agents_path, "# Project instructions\n", false);

    // CLAUDE.md MUST be ignored!
    const claude_path = try std.fmt.allocPrint(gpa, "{s}/repo/sub/CLAUDE.md", .{tmp_root});
    defer gpa.free(claude_path);
    try writeFileAtomic(gpa, io, claude_path, "# Ignored\n", false);

    const repo_dir = try std.fmt.allocPrint(gpa, "{s}/repo", .{tmp_root});
    defer gpa.free(repo_dir);
    const found = try findProjectAgentsFiles(gpa, io, sub, repo_dir);
    defer {
        for (found) |p| gpa.free(p);
        gpa.free(found);
    }
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings(agents_path, found[0]);

    // Session advisory lock prevents concurrent lock acquisition
    var lk1 = try SessionLock.acquire(gpa, io, tmp_root);
    defer lk1.release();
    try std.testing.expectError(error.SessionBusy, SessionLock.acquire(gpa, io, tmp_root));
}

test "store PersistMode, statFileSig, writeFileAtomicOpts(no fsync), and AppendHandle" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(PersistMode.durable, PersistMode.fromString("durable"));
    try std.testing.expectEqual(PersistMode.fast, PersistMode.fromString("FAST"));
    try std.testing.expectEqual(PersistMode.ephemeral, PersistMode.fromString("ephemeral"));
    try std.testing.expectEqual(PersistMode.durable, PersistMode.fromString("unknown"));
    try std.testing.expectEqualStrings("fast", PersistMode.fast.toString());

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-store-fast-{s}", .{&rh});
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }
    try ensureDir(io, tmp_root);

    // 1. writeFileAtomicOpts(..., do_fsync = false) & statFileSig unchanged vs modified
    const fpath = try std.fmt.allocPrint(gpa, "{s}/state.json", .{tmp_root});
    defer gpa.free(fpath);
    try std.testing.expect(statFileSig(io, fpath) == null);

    try writeFileAtomicOpts(gpa, io, fpath, "{\"v\":1}\n", false, false);
    const sig1 = statFileSig(io, fpath).?;
    const sig1_again = statFileSig(io, fpath).?;
    try std.testing.expect(sig1.eql(sig1_again));
    try std.testing.expect(sig1.ctime_ns > 0);
    try std.testing.expectEqual(@as(u64, 8), sig1.size);

    // Atomic replacement creates a new file/inode and new content size -> sig changes
    try writeFileAtomicOpts(gpa, io, fpath, "{\"v\":2,\"extra\":true}\n", false, false);
    const sig2 = statFileSig(io, fpath).?;
    try std.testing.expect(!sig1.eql(sig2));
    try std.testing.expectEqual(@as(u64, 21), sig2.size);

    const content = try readFileAllocAuto(gpa, io, fpath, 4096);
    defer gpa.free(content);
    try std.testing.expectEqualStrings("{\"v\":2,\"extra\":true}\n", content);

    // 2. AppendHandle multiple appends + reopen preserves existing content
    const log_path = try std.fmt.allocPrint(gpa, "{s}/logs/journal.jsonl", .{tmp_root});
    defer gpa.free(log_path);

    {
        var ah = try AppendHandle.open(io, log_path);
        defer ah.close(io);
        try ah.append(io, "{\"n\":1}\n");
        try ah.append(io, "");
        try ah.append(io, "{\"n\":2}\n");
    }
    {
        var ah2 = try AppendHandle.open(io, log_path);
        defer ah2.close(io);
        try ah2.append(io, "{\"n\":3}\n");
    }

    const log_raw = try readFileAllocAuto(gpa, io, log_path, 4096);
    defer gpa.free(log_raw);
    try std.testing.expectEqualStrings("{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n", log_raw);

    // 3. AppendHandle with O_APPEND never produces NUL-padded sparse holes after external truncation
    {
        var ah3 = try AppendHandle.open(io, log_path);
        defer ah3.close(io);
        try ah3.append(io, "{\"n\":4}\n");
        // Externally truncate file to 0 while handle remains open
        const tf = try createFileAuto(io, log_path, .{ .truncate = true, .read = false });
        tf.close(io);
        try ah3.append(io, "{\"after_trunc\":true}\n");
    }
    const trunc_raw = try readFileAllocAuto(gpa, io, log_path, 4096);
    defer gpa.free(trunc_raw);
    try std.testing.expectEqualStrings("{\"after_trunc\":true}\n", trunc_raw);
}
