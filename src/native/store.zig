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
    default_auth: core.harness.AuthMode,
    api_key_env: []const u8,
    api_base: []const u8,
    default_model: []const u8,
    default_effort: ?[]const u8 = null,
};

/// Native supported 1:1 service presets (API-key presets set `api_key_env`; OAuth presets set `default_auth`).
pub const SERVICE_PRESETS = [_]ServicePreset{
    .{
        .name = "openai",
        .label = "OpenAI",
        .provider = .openai_responses,
        .default_auth = .api_key,
        .api_key_env = "OPENAI_API_KEY",
        .api_base = "https://api.openai.com/v1",
        .default_model = "gpt-6.2-sol",
    },
    .{
        .name = "chatgpt",
        .label = "ChatGPT",
        .provider = .openai_responses,
        .default_auth = .chatgpt,
        .api_key_env = "",
        .api_base = "https://api.openai.com/v1",
        .default_model = "gpt-6.2-sol",
    },
    .{
        .name = "codex",
        .label = "Codex",
        .provider = .openai_responses,
        .default_auth = .codex,
        .api_key_env = "",
        .api_base = "https://chatgpt.com/backend-api/codex",
        .default_model = "gpt-6.2-sol",
    },
    .{
        .name = "xai",
        .label = "xAI",
        .provider = .openai_responses,
        .default_auth = .api_key,
        .api_key_env = "XAI_API_KEY",
        .api_base = "https://api.x.ai/v1",
        .default_model = "grok-4.7-build-fast",
        .default_effort = "high",
    },
    .{
        .name = "grok",
        .label = "Grok",
        .provider = .openai_responses,
        .default_auth = .grok,
        .api_key_env = "",
        .api_base = "https://api.x.ai/v1",
        .default_model = "grok-4.7-build-fast",
        .default_effort = "high",
    },
    .{
        .name = "anthropic",
        .label = "Anthropic",
        .provider = .anthropic,
        .default_auth = .api_key,
        .api_key_env = "ANTHROPIC_API_KEY",
        .api_base = "https://api.anthropic.com",
        .default_model = "claude-opus-5-6",
        .default_effort = "medium",
    },
    .{
        .name = "claude",
        .label = "Claude",
        .provider = .anthropic,
        .default_auth = .claude,
        .api_key_env = "",
        .api_base = "https://api.anthropic.com",
        .default_model = "claude-opus-5-6",
        .default_effort = "medium",
    },
    .{
        .name = "openrouter",
        .label = "OpenRouter",
        .provider = .openai_chat,
        .default_auth = .api_key,
        .api_key_env = "OPENROUTER_API_KEY",
        .api_base = "https://openrouter.ai/api/v1",
        .default_model = "anthropic/claude-opus-5.6",
    },
    .{
        .name = "gemini",
        .label = "Google Gemini",
        .provider = .openai_chat,
        .default_auth = .api_key,
        .api_key_env = "GEMINI_API_KEY",
        .api_base = "https://generativelanguage.googleapis.com/v1beta/openai",
        .default_model = "gemini-4-neon",
    },
    .{
        .name = "cerebras",
        .label = "Cerebras",
        .provider = .openai_chat,
        .default_auth = .api_key,
        .api_key_env = "CEREBRAS_API_KEY",
        .api_base = "https://api.cerebras.ai/v1",
        .default_model = "qwen-3.8-27b",
    },
};

pub fn findServicePreset(name: []const u8) ?ServicePreset {
    const canonical = if (std.ascii.eqlIgnoreCase(name, "google"))
        "gemini"
    else
        name;
    for (SERVICE_PRESETS) |p| {
        if (std.ascii.eqlIgnoreCase(p.name, canonical)) return p;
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

/// Resolves the call-trace directory as a sibling outside the session tree:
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

/// Reads a single streaming chunk from `f` into `buf`, returning `0` on EOF.
pub fn readStreamingChunk(io: Io, f: Io.File, buf: []u8) !usize {
    var slices = [_][]u8{buf};
    return f.readStreaming(io, &slices) catch |err| switch (err) {
        error.EndOfStream => return 0,
        else => |e| return e,
    };
}

fn appendStreamingLimit(
    allocator: Allocator,
    io: Io,
    f: Io.File,
    buf: *std.ArrayList(u8),
    max_bytes: usize,
    comptime fail_on_overflow: bool,
) !void {
    std.debug.assert(buf.items.len <= max_bytes);
    var tmp: [8192]u8 = undefined;
    while (true) {
        const remaining = max_bytes - buf.items.len;
        if (comptime !fail_on_overflow) {
            if (remaining == 0) break;
        }
        const want = @min(tmp.len, if (comptime fail_on_overflow) (remaining +| 1) else remaining);
        const n = try readStreamingChunk(io, f, tmp[0..want]);
        if (n == 0) break;
        if (comptime fail_on_overflow) {
            if (n > remaining) return error.StreamTooLong;
        }
        try buf.appendSlice(allocator, tmp[0..n]);
    }
}

/// Appends streaming reads from `f` into `buf` up to `max_bytes` total bytes in `buf`,
/// returning `error.StreamTooLong` if more than `max_bytes` bytes are read.
pub fn appendStreamingBounded(
    allocator: Allocator,
    io: Io,
    f: Io.File,
    buf: *std.ArrayList(u8),
    max_bytes: usize,
) !void {
    try appendStreamingLimit(allocator, io, f, buf, max_bytes, true);
}

/// Reads streaming from `f` up to `max_bytes`, returning `error.StreamTooLong` if more than
/// `max_bytes` are read.
pub fn readStreamingBounded(allocator: Allocator, io: Io, f: Io.File, max_bytes: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try appendStreamingBounded(allocator, io, f, &buf, max_bytes);
    return buf.toOwnedSlice(allocator);
}

/// Reads up to `max_bytes` from `path` (truncating cleanly at `max_bytes` without error).
pub fn readFileUpTo(allocator: Allocator, io: Io, path: []const u8, max_bytes: usize) ![]u8 {
    const f = try openFileAuto(io, path, .{ .mode = .read_only });
    defer f.close(io);
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try appendStreamingLimit(allocator, io, f, &buf, max_bytes, false);
    return buf.toOwnedSlice(allocator);
}

pub fn readFileAllocAuto(allocator: Allocator, io: Io, path: []const u8, max_bytes: usize) ![]u8 {
    const f = try openFileAuto(io, path, .{ .mode = .read_only });
    defer f.close(io);
    return readStreamingBounded(allocator, io, f, max_bytes);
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

pub fn statFromFile(io: Io, f: Io.File) ?FileStatSig {
    const st = f.stat(io) catch return null;
    return .{
        .inode = @intCast(st.inode),
        .size = st.size,
        .mtime_ns = st.mtime.nanoseconds,
        .ctime_ns = st.ctime.nanoseconds,
    };
}

pub fn statFileSig(io: Io, path: []const u8) ?FileStatSig {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return .{
        .inode = @intCast(st.inode),
        .size = st.size,
        .mtime_ns = st.mtime.nanoseconds,
        .ctime_ns = st.ctime.nanoseconds,
    };
}

pub const FileBytesWithStat = struct {
    bytes: []u8,
    stat: ?FileStatSig,
};

/// Single-open `fstat` + read of `path` (up to `max_bytes`), eliminating double-open TOCTOU windows.
pub fn readFileWithStatSig(allocator: Allocator, io: Io, path: []const u8, max_bytes: usize) !FileBytesWithStat {
    const f = try openFileAuto(io, path, .{ .mode = .read_only });
    defer f.close(io);
    const sig = statFromFile(io, f);
    return .{
        .bytes = try readStreamingBounded(allocator, io, f, max_bytes),
        .stat = sig,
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
        if (comptime isPosixFs()) {
            const fd = std.posix.openat(
                std.posix.AT.FDCWD,
                path,
                .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true },
                0o666,
            ) catch |err| switch (err) {
                error.FileNotFound => blk: {
                    if (std.fs.path.dirname(path)) |parent| {
                        if (parent.len > 0) try ensureDir(io, parent);
                    }
                    break :blk try std.posix.openat(
                        std.posix.AT.FDCWD,
                        path,
                        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true },
                        0o666,
                    );
                },
                else => return err,
            };
            return .{
                .file = .{
                    .handle = fd,
                    .flags = .{ .nonblocking = false },
                },
                .pos = 0,
            };
        }
        const f = createFileAuto(io, path, .{ .truncate = false, .read = false }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (std.fs.path.dirname(path)) |parent| {
                    if (parent.len > 0) try ensureDir(io, parent);
                }
                break :blk try createFileAuto(io, path, .{ .truncate = false, .read = false });
            },
            else => return err,
        };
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

    /// Flushes appended bytes to stable storage (`fdatasync`, falling back to `fsync`).
    pub fn sync(self: *AppendHandle, io: Io) !void {
        const f = self.file orelse return;
        if (comptime isPosixFs()) {
            try syncFdData(f.handle);
        } else {
            f.sync(io) catch |err| switch (err) {
                error.AccessDenied => {},
                else => return err,
            };
        }
    }

    pub fn close(self: *AppendHandle, io: Io) void {
        if (self.file) |f| {
            f.close(io);
            self.file = null;
        }
        self.pos = 0;
    }
};

/// Durability level for atomic writes.
/// - `.none`: write + rename with no fsync (fastest; for `.fast` persist mode / caches).
/// - `.fsync`: POSIX `fsync(2)` on file and parent directory.
/// - `.full`: macOS/iOS `fcntl(F_FULLFSYNC)` with fallback to `fsync(2)` on unsupported filesystems
///   (and `fsync(2)` on Linux/other POSIX) for crash-proof durability across power loss.
pub const SyncMode = enum {
    none,
    fsync,
    full,
};

fn isBenignFsyncErrno(err: std.posix.E) bool {
    return switch (err) {
        .INVAL, .BADF, .OPNOTSUPP => true,
        else => (@hasField(std.posix.E, "NOTSUP") and err == .NOTSUP),
    };
}

fn isUnsupportedFullFsyncErrno(err: std.posix.E) bool {
    return switch (err) {
        .INVAL, .OPNOTSUPP => true,
        else => (@hasField(std.posix.E, "NOTSUP") and err == .NOTSUP),
    };
}

fn syncFdData(fd: std.posix.fd_t) !void {
    if (comptime @hasDecl(std.posix.system, "fdatasync") and @TypeOf(std.posix.system.fdatasync) != void) {
        while (true) {
            const rc = std.posix.system.fdatasync(fd);
            const e = std.posix.errno(rc);
            switch (e) {
                .SUCCESS => return,
                .INTR => continue,
                .IO => return error.InputOutput,
                .NOSPC => return error.NoSpaceLeft,
                .DQUOT => return error.DiskQuota,
                .ROFS => return error.ReadOnlyFileSystem,
                .NOSYS => break,
                else => {
                    if (isBenignFsyncErrno(e)) break;
                    return std.posix.unexpectedErrno(e);
                },
            }
        }
    }
    try syncFdDurable(fd, false);
}

fn syncFdDurable(fd: std.posix.fd_t, full: bool) !void {
    if (comptime (builtin.os.tag == .macos or builtin.os.tag == .ios) and @hasDecl(std.posix.F, "FULLFSYNC")) {
        if (full) {
            const zero_arg: if (builtin.link_libc) c_int else usize = 0;
            while (true) {
                const rc = std.posix.system.fcntl(fd, std.posix.F.FULLFSYNC, zero_arg);
                const e = std.posix.errno(rc);
                switch (e) {
                    .SUCCESS => return,
                    .INTR => continue,
                    .IO => return error.InputOutput,
                    .NOSPC => return error.NoSpaceLeft,
                    .DQUOT => return error.DiskQuota,
                    .ROFS => return error.ReadOnlyFileSystem,
                    else => {
                        if (isUnsupportedFullFsyncErrno(e)) break;
                        return std.posix.unexpectedErrno(e);
                    },
                }
            }
        }
    }
    while (true) {
        const rc = std.posix.system.fsync(fd);
        const e = std.posix.errno(rc);
        switch (e) {
            .SUCCESS => return,
            .INTR => continue,
            .IO => return error.InputOutput,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .ROFS => return error.ReadOnlyFileSystem,
            else => {
                if (isBenignFsyncErrno(e)) return;
                return std.posix.unexpectedErrno(e);
            },
        }
    }
}

fn syncParentDirDurable(path: []const u8, full: bool) !void {
    if (comptime !isPosixFs()) return;
    const parent = std.fs.path.dirname(path) orelse ".";
    const dir_fd = std.posix.openat(
        std.posix.AT.FDCWD,
        parent,
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
        0,
    ) catch |err| switch (err) {
        error.AccessDenied, error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer _ = std.posix.system.close(dir_fd);
    try syncFdDurable(dir_fd, full);
}

/// Atomic file write (`O_EXCL` tmp -> write -> optional durable sync -> `rename` -> `fstat` open fd
/// -> optional parent-dir sync), returning the exact `FileStatSig` of the written inode without
/// a post-rename double-open TOCTOU window. Lazily creates parent directories only on `FileNotFound`
/// to save an `openat` syscall on the hot path.
pub fn writeFileAtomicWithStatSync(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    data: []const u8,
    private: bool,
    sync_mode: SyncMode,
) !?FileStatSig {
    std.debug.assert(path.len > 0 and !std.mem.endsWith(u8, path, "/"));

    var tmp_path: []u8 = &.{};
    defer if (tmp_path.len > 0) allocator.free(tmp_path);

    const create_opts: Io.Dir.CreateFileOptions = .{
        .exclusive = true,
        .truncate = true,
        .permissions = if (private) Io.File.Permissions.fromMode(0o600) else .default_file,
    };

    var f: Io.File = undefined;
    var created = false;
    var ensured_parent = false;
    var attempt: u8 = 0;
    while (attempt < 8) : (attempt += 1) {
        var rand_bytes: [6]u8 = undefined;
        io.random(&rand_bytes);
        const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const candidate = try std.fmt.allocPrint(allocator, "{s}.{s}.tmp", .{ path, &rand_hex });
        const file_res = createFileAuto(io, candidate, create_opts);
        if (file_res) |opened| {
            tmp_path = candidate;
            f = opened;
            created = true;
            break;
        } else |err| {
            if (err == error.FileNotFound and !ensured_parent) {
                ensured_parent = true;
                if (std.fs.path.dirname(path)) |parent| {
                    if (parent.len > 0) {
                        ensureDir(io, parent) catch |dir_err| {
                            allocator.free(candidate);
                            return dir_err;
                        };
                        if (createFileAuto(io, candidate, create_opts)) |opened2| {
                            tmp_path = candidate;
                            f = opened2;
                            created = true;
                            break;
                        } else |err2| {
                            allocator.free(candidate);
                            if (err2 == error.PathAlreadyExists and attempt + 1 < 8) continue;
                            return err2;
                        }
                    }
                }
            }
            allocator.free(candidate);
            if (err == error.PathAlreadyExists and attempt + 1 < 8) continue;
            return err;
        }
    }
    if (!created) return error.PathAlreadyExists;

    var file_open = true;
    var renamed = false;
    errdefer {
        if (file_open) f.close(io);
        if (!renamed) deleteFileAuto(io, tmp_path);
    }

    try f.writeStreamingAll(io, data);
    const full_sync = (sync_mode == .full);
    if (sync_mode != .none) {
        if (comptime isPosixFs()) {
            try syncFdDurable(f.handle, full_sync);
        } else {
            f.sync(io) catch |err| switch (err) {
                error.AccessDenied => {},
                else => return err,
            };
        }
    }
    if (private) {
        // Mode 0600 was already passed at creation; keep setPermissions tolerant of FUSE/FAT ENOTSUP.
        f.setPermissions(io, Io.File.Permissions.fromMode(0o600)) catch {};
    }

    var sig: ?FileStatSig = null;
    if (comptime isPosixFs()) {
        // Rename while fd stays open so `fstat(f)` observes the exact post-rename ctime/inode of
        // OUR file even if an external writer replaces `path` immediately after `rename`.
        try renameAuto(io, tmp_path, path);
        renamed = true;
        sig = statFromFile(io, f);
        f.close(io);
        file_open = false;
        if (sync_mode != .none) {
            try syncParentDirDurable(path, full_sync);
        }
    } else {
        sig = statFromFile(io, f);
        f.close(io);
        file_open = false;
        try renameAuto(io, tmp_path, path);
        renamed = true;
    }

    return sig;
}

pub fn writeFileAtomicSync(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    data: []const u8,
    private: bool,
    sync_mode: SyncMode,
) !void {
    std.debug.assert(path.len > 0 and !std.mem.endsWith(u8, path, "/"));
    _ = try writeFileAtomicWithStatSync(allocator, io, path, data, private, sync_mode);
}

/// Atomic file write (`O_EXCL` tmp -> write -> optional durable `fsync` -> `rename` -> `fstat` open fd
/// -> optional parent-dir `fsync`), returning the exact `FileStatSig` of the written inode.
pub fn writeFileAtomicWithStat(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    data: []const u8,
    private: bool,
    do_fsync: bool,
) !?FileStatSig {
    return writeFileAtomicWithStatSync(allocator, io, path, data, private, if (do_fsync) .fsync else .none);
}

/// Atomic file write (`tmp` -> write -> optional `sync` -> `rename`), optionally enforcing `0600` permissions.
pub fn writeFileAtomicOpts(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    data: []const u8,
    private: bool,
    do_fsync: bool,
) !void {
    std.debug.assert(path.len > 0 and !std.mem.endsWith(u8, path, "/"));
    _ = try writeFileAtomicWithStatSync(allocator, io, path, data, private, if (do_fsync) .fsync else .none);
}

pub fn writeFileAtomic(allocator: Allocator, io: Io, path: []const u8, data: []const u8, private: bool) !void {
    return writeFileAtomicSync(allocator, io, path, data, private, .fsync);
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

pub fn deleteTreeStrict(io: Io, path: []const u8) !void {
    const clean = std.mem.trimEnd(u8, path, "/");
    if (clean.len == 0) {
        if (path.len > 0) return error.AccessDenied;
        return;
    }
    if (std.fs.path.isAbsolute(clean)) {
        const parent = std.fs.path.dirname(clean) orelse return error.AccessDenied;
        const base = std.fs.path.basename(clean);
        if (base.len == 0) return error.AccessDenied;
        var dir = Io.Dir.openDirAbsolute(io, parent, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer dir.close(io);
        try dir.deleteTree(io, base);
    } else {
        try Io.Dir.cwd().deleteTree(io, clean);
    }
}

pub fn deleteTreeAuto(io: Io, path: []const u8) void {
    deleteTreeStrict(io, path) catch {};
}

/// Non-blocking advisory lock on `<session>/.state/session.lock`.
pub const SessionLock = struct {
    file: Io.File,
    io: Io,

    /// Attempts a non-blocking exclusive advisory lock on `<session>/.state/session.lock`.
    /// Returns `null` when another runner/handle already holds the lock.
    pub fn tryAcquire(allocator: Allocator, io: Io, session_dir: []const u8) !?SessionLock {
        const clean_dir = std.mem.trimEnd(u8, session_dir, "/");
        const state_dir = try std.fmt.allocPrint(allocator, "{s}/.state", .{clean_dir});
        defer allocator.free(state_dir);
        try ensureDir(io, state_dir);

        const lock_path = try std.fmt.allocPrint(allocator, "{s}/session.lock", .{state_dir});
        defer allocator.free(lock_path);

        const f = try createFileAuto(io, lock_path, .{ .truncate = false, .read = true });
        errdefer f.close(io);

        const locked = try f.tryLock(io, .exclusive);
        if (!locked) {
            f.close(io);
            return null;
        }
        return .{ .file = f, .io = io };
    }

    pub fn acquire(allocator: Allocator, io: Io, session_dir: []const u8) !SessionLock {
        return (try tryAcquire(allocator, io, session_dir)) orelse error.SessionBusy;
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
    bytes[6] = (bytes[6] & 0x0F) | 0x40;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;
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

fn hasGitMarker(io: Io, dir_path: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const candidate = if (std.mem.eql(u8, dir_path, "/"))
        "/.git"
    else
        std.fmt.bufPrint(&path_buf, "{s}/.git", .{dir_path}) catch return false;

    if (std.fs.path.isAbsolute(candidate)) {
        if (Io.Dir.openDirAbsolute(io, candidate, .{})) |d| {
            d.close(io);
            return true;
        } else |_| {}
    } else {
        if (Io.Dir.cwd().openDir(io, candidate, .{})) |d| {
            d.close(io);
            return true;
        } else |_| {}
    }
    if (openFileAuto(io, candidate, .{ .mode = .read_only })) |f| {
        f.close(io);
        return true;
    } else |_| {}
    return false;
}

const MAX_DIR_WALK_DEPTH: usize = 256;

/// Pure-Zig upward directory walk to find the nearest enclosing git root (handling both `.git`
/// directories and `.git` worktree/submodule files without spawning a `git` subprocess).
pub fn gitRoot(allocator: Allocator, io: Io, cwd: []const u8) ?[]u8 {
    if (cwd.len == 0) return null;
    const resolved: ?[:0]u8 = if (std.mem.indexOfScalar(u8, cwd, 0) == null)
        Io.Dir.cwd().realPathFileAlloc(io, cwd, allocator) catch null
    else
        null;
    defer if (resolved) |r| allocator.free(r);

    const start: []const u8 = if (resolved) |r| r else cwd;
    var cur: []const u8 = std.mem.trimEnd(u8, start, "/");
    if (cur.len == 0) cur = "/";

    for (0..MAX_DIR_WALK_DEPTH) |_| {
        if (hasGitMarker(io, cur)) {
            return allocator.dupe(u8, cur) catch null;
        }
        const raw_parent = std.fs.path.dirname(cur) orelse break;
        var parent = std.mem.trimEnd(u8, raw_parent, "/");
        if (parent.len == 0) parent = "/";
        if (parent.len == cur.len and std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }
    return null;
}

/// Discovers `AGENTS.md` files from git root down to `cwd` (outermost first).
pub fn findProjectAgentsFiles(allocator: Allocator, io: Io, cwd: []const u8, git_root_opt: ?[]const u8) ![][]u8 {
    const root = git_root_opt orelse cwd;
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(allocator);

    const root_clean = std.mem.trimEnd(u8, root, "/");
    var cwd_real: ?[:0]u8 = null;
    defer if (cwd_real) |r| allocator.free(r);

    var cur: []const u8 = std.mem.trimEnd(u8, cwd, "/");
    if (git_root_opt != null and !std.mem.startsWith(u8, cur, root_clean) and
        cwd.len > 0 and std.mem.indexOfScalar(u8, cwd, 0) == null)
    {
        cwd_real = Io.Dir.cwd().realPathFileAlloc(io, cwd, allocator) catch null;
        if (cwd_real) |r| {
            cur = std.mem.trimEnd(u8, r, "/");
        }
    }
    for (0..MAX_DIR_WALK_DEPTH) |_| {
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
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    var roots: std.ArrayList([]const u8) = .empty;
    try roots.append(aa, try std.fmt.allocPrint(aa, "{s}/skills", .{std.mem.trimEnd(u8, home, "/")}));
    if (include_project) {
        if (git_root_opt) |gr| {
            try roots.append(aa, try std.fmt.allocPrint(aa, "{s}/.agents/skills", .{gr}));
            try roots.append(aa, try std.fmt.allocPrint(aa, "{s}/.handz/skills", .{gr}));
        }
        if (git_root_opt == null or !std.mem.eql(u8, git_root_opt.?, cwd)) {
            try roots.append(aa, try std.fmt.allocPrint(aa, "{s}/.agents/skills", .{cwd}));
            try roots.append(aa, try std.fmt.allocPrint(aa, "{s}/.handz/skills", .{cwd}));
        }
    }

    const SkillTmp = struct {
        name: []const u8,
        description: []const u8,
        path: []const u8,
    };
    var map = std.StringHashMap(SkillTmp).init(aa);
    var order: std.ArrayList([]const u8) = .empty;

    for (roots.items) |root_path| {
        var dir = (if (std.fs.path.isAbsolute(root_path))
            Io.Dir.openDirAbsolute(io, root_path, .{ .iterate = true })
        else
            Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true })) catch continue;
        defer dir.close(io);

        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(io) catch null) |ent| {
            if (ent.kind == .directory or ent.kind == .sym_link) {
                try names.append(aa, try aa.dupe(u8, ent.name));
            }
        }
        std.sort.insertion([]const u8, names.items, {}, lessThanStr);

        for (names.items) |dname| {
            const skill_path = try std.fmt.allocPrint(aa, "{s}/{s}/SKILL.md", .{ root_path, dname });
            const content = readFileAllocAuto(aa, io, skill_path, 16 * 1024) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const fm = try prompt_mod.parseFrontMatter(aa, content[0..core.output.utf8FloorBoundary(content, 8000)]);

            const name = if (fm.name != null and fm.name.?.len > 0) fm.name.? else dname;
            const desc_raw = fm.description orelse "";
            const desc = desc_raw[0..core.output.utf8FloorBoundary(desc_raw, 500)];

            if (map.getPtr(name)) |existing| {
                existing.description = desc;
                existing.path = skill_path;
            } else {
                try map.put(name, .{ .name = name, .description = desc, .path = skill_path });
                try order.append(aa, name);
            }
        }
    }

    var out: std.ArrayList(OwnedSkill) = .empty;
    errdefer {
        for (out.items) |*s| s.deinit(allocator);
        out.deinit(allocator);
    }
    try out.ensureTotalCapacity(allocator, order.items.len);
    for (order.items) |k| {
        if (map.get(k)) |sk| {
            const name_dup = try allocator.dupe(u8, sk.name);
            errdefer allocator.free(name_dup);
            const desc_dup = try allocator.dupe(u8, sk.description);
            errdefer allocator.free(desc_dup);
            const path_dup = try allocator.dupe(u8, sk.path);
            out.appendAssumeCapacity(.{
                .name = name_dup,
                .description = desc_dup,
                .path = path_dup,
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

fn parseShellModeOpt(allocator: Allocator, cfg_json: []const u8) ?prompt_mod.ShellMode {
    if (json_util.parse(allocator, cfg_json)) |p_val| {
        var p = p_val;
        defer p.deinit();
        if (json_util.getString(p.value, "shell_mode")) |sm| {
            return prompt_mod.ShellMode.fromString(sm);
        }
    } else |_| {}
    return null;
}

/// Parses `shell_mode` from raw session or global `config.json` text (defaults to `.fast`).
pub fn parseShellModeFromConfigJson(allocator: Allocator, cfg_json: []const u8) prompt_mod.ShellMode {
    return parseShellModeOpt(allocator, cfg_json) orelse .fast;
}

fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub const SessionContextOptions = struct {
    home: []const u8,
    cwd: []const u8,
    /// Explicit shell mode; when `null`, resolved from `config_json` (if provided) or `<home>/config.json` (default `.fast`).
    shell_mode: ?prompt_mod.ShellMode = null,
    /// Optional raw session `config.json` text used to resolve `shell_mode` when `shell_mode == null`.
    config_json: ?[]const u8 = null,
    include_project: bool = true,
    include_mcp_servers: bool = true,
    environ_map: ?*const std.process.Environ.Map = null,
};

/// Shared `<context>` block builder for CLI, ACP, and MCP-serve surfaces.
/// Resolves configured MCP server names and optional fallback `shell_mode` from `<home>/config.json`,
/// discovers user/project `AGENTS.md` instructions and skills, and renders `core.prompt.buildContextBlock`.
pub fn buildContextBlockForSession(
    allocator: Allocator,
    io: Io,
    opts: SessionContextOptions,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var settings_shell_mode: ?prompt_mod.ShellMode = null;
    const mcp_names: []const []const u8 = blk: {
        if (try loadSettingsRaw(aa, io, opts.home)) |sraw| {
            if (json_util.parseLeaky(aa, sraw)) |sp_val| {
                if (json_util.getString(sp_val, "shell_mode")) |sm| {
                    settings_shell_mode = prompt_mod.ShellMode.fromString(sm);
                }
                if (opts.include_mcp_servers) {
                    if (json_util.getObject(sp_val, "mcp_servers")) |ms| {
                        var names_list: std.ArrayList([]const u8) = .empty;
                        var it = ms.iterator();
                        while (it.next()) |e| {
                            if (e.value_ptr.* != .object) continue;
                            const url_raw = json_util.getString(e.value_ptr.*, "url");
                            const cmd_raw = json_util.getString(e.value_ptr.*, "command");
                            const has_url = url_raw != null and url_raw.?.len > 0;
                            const has_cmd = cmd_raw != null and cmd_raw.?.len > 0;
                            if (has_url or has_cmd) {
                                try names_list.append(aa, e.key_ptr.*);
                            }
                        }
                        std.mem.sort([]const u8, names_list.items, {}, lessThanStr);
                        break :blk names_list.items;
                    }
                }
            } else |_| {}
        }
        break :blk &.{};
    };

    const effective_shell_mode: prompt_mod.ShellMode = opts.shell_mode orelse
        (if (opts.config_json) |cj| parseShellModeOpt(aa, cj) else null) orelse
        settings_shell_mode orelse
        .fast;

    return buildContextBlockForCwd(
        allocator,
        io,
        opts.home,
        opts.cwd,
        effective_shell_mode,
        opts.include_project,
        opts.environ_map,
        mcp_names,
    );
}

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
    cost_usd: ?f64 = null,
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
    errdefer deleteTreeAuto(io, sdir);
    const log_dir = try std.fmt.allocPrint(allocator, "{s}/log/outputs", .{sdir});
    defer allocator.free(log_dir);
    try ensureDir(io, log_dir);
    const state_dir = try std.fmt.allocPrint(allocator, "{s}/.state", .{sdir});
    defer allocator.free(state_dir);
    try ensureDir(io, state_dir);

    const prompt_path = try std.fmt.allocPrint(allocator, "{s}/prompt.md", .{sdir});
    defer allocator.free(prompt_path);
    try writeFileAtomic(allocator, io, prompt_path, prompt_mod.PROMPT_MD, false);

    const cfg_path = try std.fmt.allocPrint(allocator, "{s}/config.json", .{sdir});
    defer allocator.free(cfg_path);
    try writeFileAtomic(allocator, io, cfg_path, config_json, false);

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
        const sraw = readFileAllocAuto(allocator, io, sjson_path, 256 * 1024) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer allocator.free(sraw);

        var sp = json_util.parse(allocator, sraw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer sp.deinit();
        if (sp.value != .object) continue;

        const cwd_val = json_util.getString(sp.value, "cwd") orelse "";
        if (filter_cwd) |fc| {
            if (!std.mem.eql(u8, cwd_val, fc)) continue;
        }

        var summary = SessionMetaSummary{
            .id = &.{},
            .path = &.{},
            .cwd = &.{},
            .created = &.{},
            .title = &.{},
            .model = &.{},
            .provider = &.{},
        };
        errdefer summary.deinit(allocator);

        summary.id = try allocator.dupe(u8, ent.name);
        summary.path = try allocator.dupe(u8, sdir);
        summary.cwd = try allocator.dupe(u8, cwd_val);
        summary.created = try allocator.dupe(u8, json_util.getString(sp.value, "created") orelse "");
        summary.title = try allocator.dupe(u8, json_util.getString(sp.value, "title") orelse "");

        const cfg_path = try std.fmt.allocPrint(allocator, "{s}/config.json", .{sdir});
        defer allocator.free(cfg_path);
        if (readFileAllocAuto(allocator, io, cfg_path, 256 * 1024)) |craw| {
            defer allocator.free(craw);
            if (json_util.parse(allocator, craw)) |cp_val| {
                var cp = cp_val;
                defer cp.deinit();
                if (json_util.getString(cp.value, "model")) |m| {
                    const new_model = try allocator.dupe(u8, m);
                    allocator.free(summary.model);
                    summary.model = new_model;
                }
                if (json_util.getString(cp.value, "provider")) |pr| {
                    const new_provider = try allocator.dupe(u8, pr);
                    allocator.free(summary.provider);
                    summary.provider = new_provider;
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }

        const meta_path = try std.fmt.allocPrint(allocator, "{s}/.state/meta.json", .{sdir});
        defer allocator.free(meta_path);
        if (readFileWithStatSig(allocator, io, meta_path, 256 * 1024)) |mres| {
            defer allocator.free(mres.bytes);
            if (mres.stat) |st| {
                summary.updated_s = @intCast(@divFloor(st.mtime_ns, std.time.ns_per_s));
            }
            if (json_util.parse(allocator, mres.bytes)) |mp_val| {
                var mp = mp_val;
                defer mp.deinit();
                summary.turns = @intCast(@max(0, json_util.getInt(mp.value, "turn") orelse 0));
                summary.model_calls = @intCast(@max(0, json_util.getInt(mp.value, "model_calls") orelse 0));
                summary.input_tokens = @intCast(@max(0, json_util.getInt(mp.value, "input_tokens") orelse 0));
                summary.output_tokens = @intCast(@max(0, json_util.getInt(mp.value, "output_tokens") orelse 0));
                if (json_util.getFloat(mp.value, "cost_usd")) |cost| {
                    if (std.math.isFinite(cost) and cost >= 0 and (json_util.getBool(mp.value, "cost_known") orelse true)) {
                        summary.cost_usd = cost;
                    }
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }

        try out.append(allocator, summary);
    }

    std.sort.heap(SessionMetaSummary, out.items, {}, struct {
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
                return null;
            }
        }
    }
    return match;
}

fn ensurePrivateDir(io: Io, path: []const u8) !void {
    if (path.len == 0) return;
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) try ensureDir(io, parent);
    }
    if (std.fs.path.isAbsolute(path)) {
        Io.Dir.createDirAbsolute(io, path, Io.File.Permissions.fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    } else {
        Io.Dir.cwd().createDir(io, path, Io.File.Permissions.fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
    Io.Dir.cwd().setFilePermissions(io, path, Io.File.Permissions.fromMode(0o700), .{}) catch {};
}

fn openSubdirNoFollow(io: Io, base_fd: std.posix.fd_t, name: []const u8) !std.posix.fd_t {
    return std.posix.openat(
        base_fd,
        name,
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
        0,
    ) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymLinkLoop,
        error.NotDir => {
            // On Darwin/macOS, `openat(..., O_DIRECTORY | O_NOFOLLOW)` on a symlink returns
            // `ENOTDIR` instead of `ELOOP`. Disambiguate with `fstatat(..., AT_SYMLINK_NOFOLLOW)`.
            const base_dir: Io.Dir = .{ .handle = base_fd };
            if (base_dir.statFile(io, name, .{ .follow_symlinks = false })) |st| {
                if (st.kind == .sym_link) return error.SymLinkLoop;
            } else |_| {}
            return error.NotDir;
        },
        else => return err,
    };
}

fn openConfinedSessionSubdir(
    allocator: Allocator,
    io: Io,
    src_session_dir: []const u8,
    src_subdir: []const u8,
    subs: [2][]const u8,
    comptime propagate_oom: bool,
) Allocator.Error!?Io.Dir {
    const real_session = Io.Dir.cwd().realPathFileAlloc(io, src_session_dir, allocator) catch |err| switch (err) {
        error.OutOfMemory => if (comptime propagate_oom) return error.OutOfMemory else return null,
        else => return null,
    };
    defer allocator.free(real_session);
    const real_subdir = Io.Dir.cwd().realPathFileAlloc(io, src_subdir, allocator) catch |err| switch (err) {
        error.OutOfMemory => if (comptime propagate_oom) return error.OutOfMemory else return null,
        else => return null,
    };
    defer allocator.free(real_subdir);
    if (!isPathWithinDir(real_subdir, real_session)) return null;

    if (comptime isPosixFs()) {
        // Traverse `src_session_dir` -> `subs[0]` -> `subs[1]` with `O_NOFOLLOW` on BOTH components.
        const sess_fd = std.posix.openat(std.posix.AT.FDCWD, real_session, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) catch return null;
        defer _ = std.posix.system.close(sess_fd);
        const mid_fd = openSubdirNoFollow(io, sess_fd, subs[0]) catch return null;
        defer _ = std.posix.system.close(mid_fd);
        return .{ .handle = openSubdirNoFollow(io, mid_fd, subs[1]) catch return null };
    }
    return (if (std.fs.path.isAbsolute(src_subdir))
        Io.Dir.openDirAbsolute(io, src_subdir, .{ .iterate = true })
    else
        Io.Dir.cwd().openDir(io, src_subdir, .{ .iterate = true })) catch null;
}

const ConfinedLeaf = struct { file: Io.File, size: u64 };

fn openConfinedRegularLeaf(allocator: Allocator, io: Io, src_dir: Io.Dir, src_dir_path: []const u8, ent: anytype) Allocator.Error!?ConfinedLeaf {
    if (ent.kind != .file and ent.kind != .unknown) return null;
    if (ent.name.len == 0 or std.mem.indexOfAny(u8, ent.name, "/\\") != null) return null;
    const f: Io.File = if (comptime isPosixFs()) .{
        .handle = std.posix.openat(src_dir.handle, ent.name, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true, .NOFOLLOW = true }, 0) catch return null,
        .flags = .{ .nonblocking = true },
    } else blk: {
        const p = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ src_dir_path, ent.name });
        defer allocator.free(p);
        break :blk openFileAuto(io, p, .{ .mode = .read_only }) catch return null;
    };
    const st = f.stat(io) catch {
        f.close(io);
        return null;
    };
    if (st.kind != .file) {
        f.close(io);
        return null;
    }
    return .{ .file = f, .size = st.size };
}

fn copySessionBlobs(
    allocator: Allocator,
    io: Io,
    src_session_dir: []const u8,
    src_blobs_dir: []const u8,
    dst_blobs_dir: []const u8,
) !usize {
    var src_dir = (try openConfinedSessionSubdir(allocator, io, src_session_dir, src_blobs_dir, .{ ".state", "blobs" }, false)) orelse return 0;
    defer src_dir.close(io);

    var copied: usize = 0;
    var it = src_dir.iterate();
    while (it.next(io) catch null) |ent| {
        const leaf = (try openConfinedRegularLeaf(allocator, io, src_dir, src_blobs_dir, ent)) orelse continue;
        defer leaf.file.close(io);
        if (leaf.size > 64 * 1024 * 1024) continue;

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try buf.ensureTotalCapacity(allocator, @intCast(leaf.size));
        appendStreamingBounded(allocator, io, leaf.file, &buf, 64 * 1024 * 1024) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        // Only copy valid supported image blobs (never arbitrary non-image files).
        if (core.transcript.imageMime(buf.items) == null) continue;

        if (copied == 0) {
            try ensurePrivateDir(io, dst_blobs_dir);
        }
        const dst_file_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dst_blobs_dir, ent.name });
        defer allocator.free(dst_file_path);
        try writeFileAtomicOpts(allocator, io, dst_file_path, buf.items, true, false);
        copied += 1;
    }
    return copied;
}

fn copySessionOutputs(
    allocator: Allocator,
    io: Io,
    src_session_dir: []const u8,
    src_outputs_dir: []const u8,
    dst_outputs_dir: []const u8,
) !usize {
    var src_dir = (try openConfinedSessionSubdir(allocator, io, src_session_dir, src_outputs_dir, .{ "log", "outputs" }, true)) orelse return 0;
    defer src_dir.close(io);

    var copied: usize = 0;
    var chunk: [64 * 1024]u8 = undefined;
    var it = src_dir.iterate();
    while (it.next(io) catch null) |ent| {
        const leaf = (try openConfinedRegularLeaf(allocator, io, src_dir, src_outputs_dir, ent)) orelse continue;
        defer leaf.file.close(io);

        if (copied == 0) {
            try ensureDir(io, dst_outputs_dir);
        }
        const dst_file_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dst_outputs_dir, ent.name });
        defer allocator.free(dst_file_path);

        const dst_f = try createFileAuto(io, dst_file_path, .{ .truncate = true, .read = false });
        var dst_open = true;
        errdefer {
            if (dst_open) dst_f.close(io);
            deleteFileAuto(io, dst_file_path);
        }
        while (true) {
            const n = try readStreamingChunk(io, leaf.file, &chunk);
            if (n == 0) break;
            try dst_f.writeStreamingAll(io, chunk[0..n]);
        }
        dst_f.close(io);
        dst_open = false;
        copied += 1;
    }
    return copied;
}

fn collectDirPathPrefixes(
    aa: Allocator,
    io: Io,
    home: []const u8,
    clean_src: []const u8,
    rel_subdir: []const u8,
    src_subdir: []const u8,
) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(aa, src_subdir);

    const src_real: ?[:0]u8 = if (std.mem.indexOfScalar(u8, src_subdir, 0) == null)
        Io.Dir.cwd().realPathFileAlloc(io, src_subdir, aa) catch null
    else
        null;
    if (src_real) |r| {
        try list.append(aa, r);

        // Also include `<home>/sessions/<src_name>/<rel_subdir>` if `src_dir` was supplied via its
        // resolved realpath (e.g. `/private/var/...`) while logs recorded the logical symlinked `home` path (`/var/...`).
        const src_name = std.fs.path.basename(clean_src);
        if (src_name.len > 0 and home.len > 0) {
            const candidate = try std.fmt.allocPrint(aa, "{s}/sessions/{s}/{s}", .{
                std.mem.trimEnd(u8, home, "/"),
                src_name,
                rel_subdir,
            });
            if (!std.mem.eql(u8, candidate, src_subdir) and std.mem.indexOfScalar(u8, candidate, 0) == null) {
                if (Io.Dir.cwd().realPathFileAlloc(io, candidate, aa)) |cand_real| {
                    if (std.mem.eql(u8, cand_real, r)) {
                        try list.append(aa, candidate);
                    }
                } else |_| {}
            }
        }
    }
    return list.items;
}

fn jsonStringInnerAlloc(allocator: Allocator, s: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    json_util.writeJsonString(&out.writer, s) catch return error.OutOfMemory;
    const quoted = out.written();
    if (quoted.len >= 2 and quoted[0] == '"' and quoted[quoted.len - 1] == '"') {
        return allocator.dupe(u8, quoted[1 .. quoted.len - 1]);
    }
    return allocator.dupe(u8, quoted);
}

fn isPathPrefixTerminator(bytes: []const u8, end_idx: usize) bool {
    if (end_idx >= bytes.len) return true;
    const ch = bytes[end_idx];
    return ch == '/' or ch == '"' or ch == '\\' or ch == '\'' or ch == ']' or ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

/// Replaces occurrences of source directory prefixes (both logical and resolved realpath,
/// e.g. `/var` vs `/private/var` on macOS) with `dst_dir` inside JSON/JSONL text using a single-pass
/// scan. Returns `null` when no replacements are needed.
fn rewriteJsonPathPrefixes(
    allocator: Allocator,
    bytes: []const u8,
    src_prefixes: []const []const u8,
    dst_dir: []const u8,
) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const dst_clean = std.mem.trimEnd(u8, dst_dir, "/");
    const esc_dst = try jsonStringInnerAlloc(aa, dst_clean);

    var needles: std.ArrayList([]const u8) = .empty;
    for (src_prefixes) |raw_p| {
        const clean_p = std.mem.trimEnd(u8, raw_p, "/");
        if (clean_p.len == 0) continue;
        const esc = try jsonStringInnerAlloc(aa, clean_p);
        var dup = false;
        for (needles.items) |existing| {
            if (std.mem.eql(u8, existing, esc)) {
                dup = true;
                break;
            }
        }
        if (!dup) try needles.append(aa, esc);
    }
    if (needles.items.len == 0) return null;

    // Sort longest first so a realpath prefix (e.g. `/private/var/...`) takes precedence over
    // a shorter logical suffix (`/var/...`).
    std.sort.insertion([]const u8, needles.items, {}, struct {
        fn gt(_: void, a: []const u8, b: []const u8) bool {
            return a.len > b.len;
        }
    }.gt);

    var any_present = false;
    for (needles.items) |n| {
        if (std.mem.indexOf(u8, bytes, n) != null) {
            any_present = true;
            break;
        }
    }
    if (!any_present) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var changed = false;
    var pos: usize = 0;
    while (pos < bytes.len) {
        var best_idx: ?usize = null;
        var best_len: usize = 0;
        for (needles.items) |n| {
            if (std.mem.indexOfPos(u8, bytes, pos, n)) |idx| {
                if (best_idx == null or idx < best_idx.? or (idx == best_idx.? and n.len > best_len)) {
                    best_idx = idx;
                    best_len = n.len;
                }
            }
        }
        const idx = best_idx orelse {
            if (changed) try out.appendSlice(allocator, bytes[pos..]);
            break;
        };
        if (isPathPrefixTerminator(bytes, idx + best_len)) {
            if (!changed) {
                try out.ensureTotalCapacity(allocator, bytes.len);
                try out.appendSlice(allocator, bytes[0..idx]);
                changed = true;
            } else {
                try out.appendSlice(allocator, bytes[pos..idx]);
            }
            try out.appendSlice(allocator, esc_dst);
            pos = idx + best_len;
        } else {
            if (changed) try out.appendSlice(allocator, bytes[pos .. idx + 1]);
            pos = idx + 1;
        }
    }

    if (!changed) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

pub fn forkSession(allocator: Allocator, io: Io, home: []const u8, src_dir: []const u8) ![]u8 {
    const clean_src = std.mem.trimEnd(u8, src_dir, "/");

    // Verify `clean_src` exists before acquiring `SessionLock` so we never create `.state/` inside a missing path.
    var src_probe = if (std.fs.path.isAbsolute(clean_src))
        try Io.Dir.openDirAbsolute(io, clean_src, .{})
    else
        try Io.Dir.cwd().openDir(io, clean_src, .{});
    src_probe.close(io);

    var src_lock = (try SessionLock.tryAcquire(allocator, io, clean_src)) orelse return error.SessionBusy;
    defer src_lock.release();

    const cfg_src = try std.fmt.allocPrint(allocator, "{s}/config.json", .{clean_src});
    defer allocator.free(cfg_src);
    const cfg_raw = try readFileAllocAuto(allocator, io, cfg_src, 1024 * 1024);
    defer allocator.free(cfg_raw);

    const sj_src = try std.fmt.allocPrint(allocator, "{s}/session.json", .{clean_src});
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
    errdefer {
        deleteTreeAuto(io, new_dir);
        allocator.free(new_dir);
    }

    const clean_dst = std.mem.trimEnd(u8, new_dir, "/");
    var prefix_arena = std.heap.ArenaAllocator.init(allocator);
    defer prefix_arena.deinit();
    const pa = prefix_arena.allocator();

    const src_blobs_dir = try std.fmt.allocPrint(pa, "{s}/.state/blobs", .{clean_src});
    const dst_blobs_dir = try std.fmt.allocPrint(pa, "{s}/.state/blobs", .{clean_dst});
    const src_outputs_dir = try std.fmt.allocPrint(pa, "{s}/log/outputs", .{clean_src});
    const dst_outputs_dir = try std.fmt.allocPrint(pa, "{s}/log/outputs", .{clean_dst});

    const blob_prefixes = try collectDirPathPrefixes(pa, io, home, clean_src, ".state/blobs", src_blobs_dir);
    const output_prefixes = try collectDirPathPrefixes(pa, io, home, clean_src, "log/outputs", src_outputs_dir);

    const copied_blobs = try copySessionBlobs(allocator, io, src_dir, src_blobs_dir, dst_blobs_dir);
    const copied_outputs = try copySessionOutputs(allocator, io, src_dir, src_outputs_dir, dst_outputs_dir);

    const copy_files = [_][]const u8{
        "prompt.md",
        "transcript.json",
        ".state/meta.json",
        ".state/transcript.last_good.json",
        "log/journal.jsonl",
    };
    var orig_transcript_sha: ?[64]u8 = null;
    var rewritten_transcript_sha: ?[64]u8 = null;
    for (copy_files) |rel| {
        const sp = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ clean_src, rel });
        defer allocator.free(sp);
        const dp = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ clean_dst, rel });
        defer allocator.free(dp);
        if (readFileAllocAuto(allocator, io, sp, 64 * 1024 * 1024)) |bytes| {
            defer allocator.free(bytes);

            if (std.mem.eql(u8, rel, ".state/meta.json")) {
                var meta_arena = std.heap.ArenaAllocator.init(allocator);
                defer meta_arena.deinit();
                const ma = meta_arena.allocator();
                if (json_util.parseLeaky(ma, bytes)) |parsed_meta| {
                    if (parsed_meta == .object) {
                        var obj = parsed_meta.object;
                        const fresh_sid = generateUuidHex32(io);
                        try json_util.putString(ma, &obj, "session_id", &fresh_sid);
                        if (orig_transcript_sha) |orig_sha| {
                            if (rewritten_transcript_sha) |new_sha| {
                                if (json_util.getString(Value{ .object = obj }, "transcript_sha")) |rec_sha| {
                                    if (std.mem.eql(u8, rec_sha, &orig_sha)) {
                                        try json_util.putString(ma, &obj, "transcript_sha", &new_sha);
                                    }
                                }
                            }
                        }
                        const encoded = try json_util.stringifyPretty(ma, Value{ .object = obj });
                        const with_nl = try std.fmt.allocPrint(ma, "{s}\n", .{encoded});
                        try writeFileAtomic(allocator, io, dp, with_nl, false);
                        continue;
                    }
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                }
            }

            const is_primary_transcript = std.mem.eql(u8, rel, "transcript.json");
            const is_transcript = is_primary_transcript or
                std.mem.eql(u8, rel, ".state/transcript.last_good.json");
            const is_journal = std.mem.eql(u8, rel, "log/journal.jsonl");

            var cur: []const u8 = bytes;
            var owned_cur: ?[]u8 = null;
            defer if (owned_cur) |b| allocator.free(b);

            if ((is_transcript or is_journal) and copied_blobs > 0) {
                if (try rewriteJsonPathPrefixes(allocator, cur, blob_prefixes, dst_blobs_dir)) |rewritten| {
                    if (owned_cur) |old| allocator.free(old);
                    owned_cur = rewritten;
                    cur = rewritten;
                }
            }
            if ((is_transcript or is_journal) and copied_outputs > 0) {
                if (try rewriteJsonPathPrefixes(allocator, cur, output_prefixes, dst_outputs_dir)) |rewritten| {
                    if (owned_cur) |old| allocator.free(old);
                    owned_cur = rewritten;
                    cur = rewritten;
                }
            }
            if (is_primary_transcript and owned_cur != null) {
                orig_transcript_sha = json_util.sha256Hex(bytes);
                rewritten_transcript_sha = json_util.sha256Hex(cur);
            }
            try writeFileAtomic(allocator, io, dp, cur, false);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    return new_dir;
}

pub fn removeSession(allocator: Allocator, io: Io, session_dir: []const u8) !void {
    const clean_dir = std.mem.trimEnd(u8, session_dir, "/");
    var lk_opt: ?SessionLock = null;
    defer if (lk_opt) |*lk| lk.release();

    const dir_exists = blk: {
        var d = (if (std.fs.path.isAbsolute(clean_dir))
            Io.Dir.openDirAbsolute(io, clean_dir, .{})
        else
            Io.Dir.cwd().openDir(io, clean_dir, .{})) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return err,
        };
        d.close(io);
        break :blk true;
    };
    if (dir_exists) {
        lk_opt = (try SessionLock.tryAcquire(allocator, io, clean_dir)) orelse return error.SessionActive;
    }

    const tdir = try traceDir(allocator, session_dir);
    defer allocator.free(tdir);
    try deleteTreeStrict(io, session_dir);
    try deleteTreeStrict(io, tdir);
}

pub const RegularImage = struct {
    media_type: []const u8,
    bytes: []u8,

    pub fn deinit(self: *RegularImage, allocator: Allocator) void {
        allocator.free(self.bytes);
        self.bytes = &.{};
    }
};

fn isPathWithinDir(path: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    const clean_root = std.mem.trimEnd(u8, root, "/");
    if (clean_root.len == 0) {
        return path.len > 0 and path[0] == '/';
    }
    if (std.mem.eql(u8, path, clean_root)) return true;
    return path.len > clean_root.len and
        std.mem.startsWith(u8, path, clean_root) and
        path[clean_root.len] == '/';
}

fn isPathStrictlyWithinDir(path: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    const clean_root = std.mem.trimEnd(u8, root, "/");
    if (clean_root.len == 0) {
        return path.len > 1 and path[0] == '/';
    }
    return path.len > clean_root.len + 1 and
        std.mem.startsWith(u8, path, clean_root) and
        path[clean_root.len] == '/';
}

fn readRegularImageFromFile(
    allocator: Allocator,
    io: Io,
    f: Io.File,
    max_bytes: usize,
) !RegularImage {
    const st = try f.stat(io);
    if (st.kind != .file) return error.NotRegularFile;
    if (st.size > max_bytes) return error.ImageTooLarge;

    var head: [12]u8 = undefined;
    var head_len: usize = 0;
    while (head_len < head.len) {
        const n = try readStreamingChunk(io, f, head[head_len..]);
        if (n == 0) break;
        head_len += n;
    }
    if (head_len > max_bytes) return error.ImageTooLarge;
    const media_type = core.transcript.imageMime(head[0..head_len]) orelse return error.UnsupportedImageFormat;

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    const hint: usize = @intCast(@min(st.size, @as(u64, max_bytes)));
    try buf.ensureTotalCapacity(allocator, @max(hint, head_len));
    try buf.appendSlice(allocator, head[0..head_len]);

    appendStreamingBounded(allocator, io, f, &buf, max_bytes) catch |err| switch (err) {
        error.StreamTooLong => return error.ImageTooLarge,
        else => |e| return e,
    };

    return .{
        .media_type = media_type,
        .bytes = try buf.toOwnedSlice(allocator),
    };
}

/// Opens `abs_path` non-blockingly (`O_RDONLY | O_NONBLOCK | O_CLOEXEC` on POSIX so FIFOs never
/// deadlock), verifies `fstat` reports a regular file on that single open descriptor (zero TOCTOU
/// double-open), checks `max_bytes`, pre-sniffs the first 12 bytes via `core.transcript.imageMime`
/// before reading the remainder, and returns the validated image bytes + MIME type.
pub fn readRegularImageNonBlocking(
    allocator: Allocator,
    io: Io,
    abs_path: []const u8,
    max_bytes: usize,
) !RegularImage {
    if (abs_path.len == 0 or std.mem.indexOfScalar(u8, abs_path, 0) != null) {
        return error.InvalidPath;
    }

    const f: Io.File = if (comptime isPosixFs()) blk: {
        const fd = std.posix.openat(
            std.posix.AT.FDCWD,
            abs_path,
            .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true },
            0,
        ) catch |err| switch (err) {
            error.IsDir => return error.NotRegularFile,
            else => return err,
        };
        break :blk .{
            .handle = fd,
            .flags = .{ .nonblocking = true },
        };
    } else openFileAuto(io, abs_path, .{ .mode = .read_only }) catch |err| switch (err) {
        error.IsDir => return error.NotRegularFile,
        else => return err,
    };
    defer f.close(io);

    return readRegularImageFromFile(allocator, io, f, max_bytes);
}

/// Lexically normalizes a path under a confined root into its relative component list.
/// Returns `error.OutsideRoot` if `..` would traverse above the root, or `error.NotRegularFile`
/// if the resulting path refers to the root directory itself.
fn collectConfinedComponents(allocator: Allocator, rel_path: []const u8) !std.ArrayList([]const u8) {
    var comps: std.ArrayList([]const u8) = .empty;
    errdefer comps.deinit(allocator);
    var it = std.mem.splitScalar(u8, rel_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (comps.items.len == 0) return error.OutsideRoot;
            _ = comps.pop();
            continue;
        }
        try comps.append(allocator, seg);
    }
    if (comps.items.len == 0) return error.NotRegularFile;
    return comps;
}

fn stripDirPrefix(abs_path: []const u8, root: []const u8) ?[]const u8 {
    if (root.len == 0) return null;
    const clean_root = std.mem.trimEnd(u8, root, "/");
    if (clean_root.len == 0) {
        if (abs_path.len > 1 and abs_path[0] == '/') return abs_path[1..];
        return null;
    }
    if (abs_path.len <= clean_root.len + 1) return null;
    if (!std.mem.startsWith(u8, abs_path, clean_root)) return null;
    if (abs_path[clean_root.len] != '/') return null;
    return abs_path[clean_root.len + 1 ..];
}

/// Lexically normalizes an absolute path (`/`-prefixed), collapsing `.`, `//`, and `..` without
/// touching the filesystem.
fn normalizeAbsPathLexical(allocator: Allocator, abs_path: []const u8) ![]u8 {
    var comps: std.ArrayList([]const u8) = .empty;
    defer comps.deinit(allocator);
    var it = std.mem.splitScalar(u8, abs_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (comps.items.len > 0) _ = comps.pop();
            continue;
        }
        try comps.append(allocator, seg);
    }
    if (comps.items.len == 0) return allocator.dupe(u8, "/");
    var total: usize = 0;
    for (comps.items) |c| total += 1 + c.len;
    var out = try allocator.alloc(u8, total);
    var pos: usize = 0;
    for (comps.items) |c| {
        out[pos] = '/';
        pos += 1;
        @memcpy(out[pos .. pos + c.len], c);
        pos += c.len;
    }
    return out;
}

/// Opens a file strictly underneath `root_fd` by walking each path component via
/// `openat(..., O_NOFOLLOW | O_CLOEXEC)` so neither intermediate directories nor the leaf
/// can be swapped to a symlink escaping the confined root (race-free on macOS and Linux).
fn openConfinedImageFd(io: Io, root_fd: std.posix.fd_t, comps: []const []const u8) !std.posix.fd_t {
    if (comps.len == 0) return error.NotRegularFile;
    var cur_fd = root_fd;
    var owned_cur = false;
    defer if (owned_cur) {
        _ = std.posix.system.close(cur_fd);
    };

    for (comps[0 .. comps.len - 1]) |dir_comp| {
        const next_fd = openSubdirNoFollow(io, cur_fd, dir_comp) catch |err| switch (err) {
            error.SymLinkLoop => return error.SymlinkRejected,
            error.NotDir => return error.NotRegularFile,
            else => return err,
        };
        if (owned_cur) _ = std.posix.system.close(cur_fd);
        cur_fd = next_fd;
        owned_cur = true;
    }

    const leaf = comps[comps.len - 1];
    return std.posix.openat(
        cur_fd,
        leaf,
        .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true },
        0,
    ) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymlinkRejected,
        error.IsDir => return error.NotRegularFile,
        else => return err,
    };
}

/// Local image path materializer context for loading confined images across all providers.
pub const ImageLoaderCtx = struct {
    io: Io,
    workdir: []const u8,
    session_dir: []const u8 = "",
};

pub fn loadImageBlob(ctx_ptr: *anyopaque, allocator: Allocator, raw_path: []const u8) pmod.ImageLoadResult {
    const ctx: *const ImageLoaderCtx = @ptrCast(@alignCast(ctx_ptr));
    if (raw_path.len == 0) return .{ .unavailable = "missing or invalid source and no local image path." };
    if (std.mem.indexOfScalar(u8, raw_path, 0) != null) return .{ .unavailable = "local image path contains a NUL byte." };

    if (comptime isPosixFs()) {
        const workdir_real: ?[:0]u8 = if (ctx.workdir.len > 0 and std.mem.indexOfScalar(u8, ctx.workdir, 0) == null)
            Io.Dir.cwd().realPathFileAlloc(ctx.io, ctx.workdir, allocator) catch null
        else
            null;
        defer if (workdir_real) |p| allocator.free(p);

        const session_real: ?[:0]u8 = if (ctx.session_dir.len > 0 and std.mem.indexOfScalar(u8, ctx.session_dir, 0) == null)
            Io.Dir.cwd().realPathFileAlloc(ctx.io, ctx.session_dir, allocator) catch null
        else
            null;
        defer if (session_real) |p| allocator.free(p);

        const blobs_logical: ?[]u8 = if (ctx.session_dir.len > 0 and std.mem.indexOfScalar(u8, ctx.session_dir, 0) == null)
            std.fmt.allocPrint(allocator, "{s}/.state/blobs", .{std.mem.trimEnd(u8, ctx.session_dir, "/")}) catch return .{ .unavailable = "out of memory" }
        else
            null;
        defer if (blobs_logical) |p| allocator.free(p);

        const blobs_real: ?[:0]u8 = if (blobs_logical) |bd|
            Io.Dir.cwd().realPathFileAlloc(ctx.io, bd, allocator) catch null
        else
            null;
        defer if (blobs_real) |p| allocator.free(p);

        var in_blobs = false;
        var norm_abs: ?[]u8 = null;
        defer if (norm_abs) |p| allocator.free(p);

        const rel_subpath: []const u8 = if (std.fs.path.isAbsolute(raw_path)) blk: {
            const norm = normalizeAbsPathLexical(allocator, raw_path) catch return .{ .unavailable = "out of memory" };
            norm_abs = norm;

            if (blobs_real) |br| {
                if (stripDirPrefix(norm, br)) |rel| {
                    in_blobs = true;
                    break :blk rel;
                }
            }
            if (blobs_logical) |bl| {
                const bl_norm = normalizeAbsPathLexical(allocator, bl) catch return .{ .unavailable = "out of memory" };
                defer allocator.free(bl_norm);
                if (stripDirPrefix(norm, bl_norm)) |rel| {
                    in_blobs = true;
                    break :blk rel;
                }
            }
            if (workdir_real) |wr| {
                if (stripDirPrefix(norm, wr)) |rel| {
                    break :blk rel;
                }
            }
            if (ctx.workdir.len > 0 and std.fs.path.isAbsolute(ctx.workdir)) {
                const wd_norm = normalizeAbsPathLexical(allocator, ctx.workdir) catch return .{ .unavailable = "out of memory" };
                defer allocator.free(wd_norm);
                if (stripDirPrefix(norm, wd_norm)) |rel| {
                    break :blk rel;
                }
            }
            return .{ .unavailable = "image path is outside workdir and session blobs." };
        } else blk: {
            if (ctx.workdir.len == 0) {
                return .{ .unavailable = "image path is outside workdir and session blobs." };
            }
            break :blk raw_path;
        };

        var comps = collectConfinedComponents(allocator, rel_subpath) catch |err| switch (err) {
            error.OutsideRoot => return .{ .unavailable = "image path is outside workdir and session blobs." },
            error.NotRegularFile => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or is not a regular file.", .{raw_path}) catch "not a regular file" },
            error.OutOfMemory => return .{ .unavailable = "out of memory" },
        };
        defer comps.deinit(allocator);

        const root_fd: std.posix.fd_t = if (in_blobs) blk: {
            const s_root = session_real orelse return .{ .unavailable = "image path is outside workdir and session blobs." };
            const sess_fd = std.posix.openat(
                std.posix.AT.FDCWD,
                s_root,
                .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
                0,
            ) catch return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or could not be opened.", .{raw_path}) catch "unreadable image" };
            defer _ = std.posix.system.close(sess_fd);
            const state_fd = openSubdirNoFollow(ctx.io, sess_fd, ".state") catch |err| switch (err) {
                error.SymLinkLoop => return .{ .unavailable = "image path contains a symlink or is outside workdir and session blobs." },
                else => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or could not be opened.", .{raw_path}) catch "unreadable image" },
            };
            defer _ = std.posix.system.close(state_fd);
            break :blk openSubdirNoFollow(ctx.io, state_fd, "blobs") catch |err| switch (err) {
                error.SymLinkLoop => return .{ .unavailable = "image path contains a symlink or is outside workdir and session blobs." },
                else => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or could not be opened.", .{raw_path}) catch "unreadable image" },
            };
        } else blk: {
            const w_root = workdir_real orelse return .{ .unavailable = "image path is outside workdir and session blobs." };
            break :blk std.posix.openat(
                std.posix.AT.FDCWD,
                w_root,
                .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
                0,
            ) catch return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or could not be opened.", .{raw_path}) catch "unreadable image" };
        };
        defer _ = std.posix.system.close(root_fd);

        const file_fd = openConfinedImageFd(ctx.io, root_fd, comps.items) catch |err| switch (err) {
            error.SymlinkRejected => return .{ .unavailable = "image path contains a symlink or is outside workdir and session blobs." },
            error.FileNotFound => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or could not be opened.", .{raw_path}) catch "unreadable image" },
            error.NotRegularFile => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or is not a regular file.", .{raw_path}) catch "not a regular file" },
            else => return .{ .unavailable = "could not read image file" },
        };
        const f: Io.File = .{ .handle = file_fd, .flags = .{ .nonblocking = true } };
        defer f.close(ctx.io);

        var img = readRegularImageFromFile(allocator, ctx.io, f, 32 * 1024 * 1024) catch |err| switch (err) {
            error.NotRegularFile => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or is not a regular file.", .{raw_path}) catch "not a regular file" },
            error.ImageTooLarge => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' exceeds the maximum image size (32 MiB).", .{raw_path}) catch "image too large" },
            error.UnsupportedImageFormat => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' is not a supported PNG, JPEG, GIF or WEBP image.", .{raw_path}) catch "unsupported image" },
            error.OutOfMemory => return .{ .unavailable = "out of memory" },
            else => return .{ .unavailable = "could not read image file" },
        };
        defer img.deinit(allocator);

        const enc_len = std.base64.standard.Encoder.calcSize(img.bytes.len);
        const b64 = allocator.alloc(u8, enc_len) catch return .{ .unavailable = "out of memory" };
        _ = std.base64.standard.Encoder.encode(b64, img.bytes);
        return .{ .ok = .{
            .media_type = img.media_type,
            .base64_data = b64,
            .is_immutable_blob = in_blobs,
        } };
    }

    const full_path = if (std.fs.path.isAbsolute(raw_path))
        allocator.dupe(u8, raw_path) catch return .{ .unavailable = "out of memory" }
    else if (ctx.workdir.len > 0)
        std.fmt.allocPrint(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, ctx.workdir, "/"), raw_path }) catch return .{ .unavailable = "out of memory" }
    else
        allocator.dupe(u8, raw_path) catch return .{ .unavailable = "out of memory" };
    defer allocator.free(full_path);

    const real_path = Io.Dir.cwd().realPathFileAlloc(ctx.io, full_path, allocator) catch {
        return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or could not be opened.", .{raw_path}) catch "unreadable image" };
    };
    defer allocator.free(real_path);

    const workdir_real: ?[:0]u8 = if (ctx.workdir.len > 0 and std.mem.indexOfScalar(u8, ctx.workdir, 0) == null)
        Io.Dir.cwd().realPathFileAlloc(ctx.io, ctx.workdir, allocator) catch null
    else
        null;
    defer if (workdir_real) |p| allocator.free(p);

    const blobs_real: ?[:0]u8 = if (ctx.session_dir.len > 0 and std.mem.indexOfScalar(u8, ctx.session_dir, 0) == null) blk: {
        const blobs_dir = std.fmt.allocPrint(allocator, "{s}/.state/blobs", .{std.mem.trimEnd(u8, ctx.session_dir, "/")}) catch break :blk null;
        defer allocator.free(blobs_dir);
        break :blk Io.Dir.cwd().realPathFileAlloc(ctx.io, blobs_dir, allocator) catch null;
    } else null;
    defer if (blobs_real) |p| allocator.free(p);

    const in_blobs = blobs_real != null and isPathWithinDir(real_path, blobs_real.?);
    const in_workdir = workdir_real != null and isPathWithinDir(real_path, workdir_real.?);
    if (!in_blobs and !in_workdir) {
        return .{ .unavailable = "image path is outside workdir and session blobs." };
    }

    var img = readRegularImageNonBlocking(allocator, ctx.io, real_path, 32 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or could not be opened.", .{raw_path}) catch "unreadable image" },
        error.NotRegularFile => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' does not exist or is not a regular file.", .{raw_path}) catch "not a regular file" },
        error.ImageTooLarge => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' exceeds the maximum image size (32 MiB).", .{raw_path}) catch "image too large" },
        error.UnsupportedImageFormat => return .{ .unavailable = std.fmt.allocPrint(allocator, "'{s}' is not a supported PNG, JPEG, GIF or WEBP image.", .{raw_path}) catch "unsupported image" },
        error.OutOfMemory => return .{ .unavailable = "out of memory" },
        else => return .{ .unavailable = "could not read image file" },
    };
    defer img.deinit(allocator);

    const enc_len = std.base64.standard.Encoder.calcSize(img.bytes.len);
    const b64 = allocator.alloc(u8, enc_len) catch return .{ .unavailable = "out of memory" };
    _ = std.base64.standard.Encoder.encode(b64, img.bytes);
    return .{ .ok = .{
        .media_type = img.media_type,
        .base64_data = b64,
        .is_immutable_blob = in_blobs,
    } };
}

pub const DEFAULT_MAX_ATTACHMENT_BYTES: usize = 4_000_000;

pub const StoredBlob = struct {
    blob_path: []u8,
    sha256_hex: [64]u8,
    media_type: []const u8,
    bytes_len: usize,
    width: ?u32,
    height: ?u32,

    pub fn deinit(self: *StoredBlob, allocator: Allocator) void {
        allocator.free(self.blob_path);
    }
};

/// Copies a local image into `{session_dir}/.state/blobs/{sha256}.{ext}` as a content-addressed
/// immutable private (`0600`) blob, returning its metadata and parsed dimensions.
pub fn storeAttachmentBlob(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    src_path: []const u8,
    cwd: []const u8,
    max_bytes: usize,
) !StoredBlob {
    if (src_path.len == 0 or
        std.mem.indexOfScalar(u8, src_path, 0) != null or
        std.mem.indexOfScalar(u8, cwd, 0) != null)
    {
        return error.InvalidPath;
    }

    const effective_max = if (max_bytes == 0) DEFAULT_MAX_ATTACHMENT_BYTES else max_bytes;

    const full_src = if (std.fs.path.isAbsolute(src_path))
        try allocator.dupe(u8, src_path)
    else if (cwd.len > 0)
        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, cwd, "/"), src_path })
    else
        try allocator.dupe(u8, src_path);
    defer allocator.free(full_src);

    var img = readRegularImageNonBlocking(allocator, io, full_src, effective_max) catch |err| switch (err) {
        error.NotRegularFile => return error.InvalidImageFile,
        else => return err,
    };
    defer img.deinit(allocator);
    const data = img.bytes;
    const media_type = img.media_type;
    const ext: []const u8 = if (std.mem.eql(u8, media_type, "image/png"))
        "png"
    else if (std.mem.eql(u8, media_type, "image/jpeg"))
        "jpg"
    else if (std.mem.eql(u8, media_type, "image/gif"))
        "gif"
    else if (std.mem.eql(u8, media_type, "image/webp"))
        "webp"
    else
        return error.UnsupportedImageFormat;

    const sha256_hex = json_util.sha256Hex(data);
    const clean_dir = std.mem.trimEnd(u8, session_dir, "/");
    const blobs_dir = try std.fmt.allocPrint(allocator, "{s}/.state/blobs", .{clean_dir});
    defer allocator.free(blobs_dir);
    try ensurePrivateDir(io, blobs_dir);

    const blob_path = try std.fmt.allocPrint(allocator, "{s}/{s}.{s}", .{ blobs_dir, &sha256_hex, ext });
    errdefer allocator.free(blob_path);

    if (!fileExists(io, blob_path)) {
        try writeFileAtomicOpts(allocator, io, blob_path, data, true, false);
    }

    const dims = core.transcript.imageDimsFromBytes(data);
    return .{
        .blob_path = blob_path,
        .sha256_hex = sha256_hex,
        .media_type = media_type,
        .bytes_len = data.len,
        .width = dims.w,
        .height = dims.h,
    };
}

pub fn enqueueAttachment(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    blob_path: []const u8,
    orig_path: []const u8,
    media_type: []const u8,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;

    w.writeAll("{\"blob_path\":") catch return error.OutOfMemory;
    json_util.writeJsonString(w, blob_path) catch return error.OutOfMemory;
    w.writeAll(",\"orig_path\":") catch return error.OutOfMemory;
    json_util.writeJsonString(w, orig_path) catch return error.OutOfMemory;
    w.writeAll(",\"media_type\":") catch return error.OutOfMemory;
    json_util.writeJsonString(w, media_type) catch return error.OutOfMemory;
    w.writeAll("}\n") catch return error.OutOfMemory;

    const line = try out.toOwnedSlice();
    defer allocator.free(line);

    const clean_dir = std.mem.trimEnd(u8, session_dir, "/");
    const lock_path = try std.fmt.allocPrint(allocator, "{s}/.state/attachments.lock", .{clean_dir});
    defer allocator.free(lock_path);
    var lk = try FileLock.acquire(io, lock_path);
    defer lk.release();

    const qpath = try std.fmt.allocPrint(allocator, "{s}/.state/attachments.jsonl", .{clean_dir});
    defer allocator.free(qpath);
    try appendFile(io, qpath, line);
}

pub const PendingAttachment = struct {
    blob_path: []u8,
    orig_path: []u8,
    media_type: []u8,

    pub fn deinit(self: *PendingAttachment, allocator: Allocator) void {
        allocator.free(self.blob_path);
        allocator.free(self.orig_path);
        allocator.free(self.media_type);
    }
};

pub const DrainedAttachments = struct {
    items: []PendingAttachment = &.{},
    drain_files: [][]u8 = &.{},

    /// Unlinks committed `.drain.*.jsonl` files on disk and clears `drain_files`.
    /// Call ONLY after the drained attachments have been persisted into the session transcript.
    pub fn commitDrainFiles(self: *DrainedAttachments, allocator: Allocator, io: Io) void {
        deleteDrainFiles(allocator, io, self.drain_files);
        if (self.drain_files.len > 0) allocator.free(self.drain_files);
        self.drain_files = &.{};
    }

    /// Frees memory WITHOUT deleting `drain_files` on disk so a crash or OOM before
    /// transcript persistence leaves the `.drain.*.jsonl` files recoverable on next startup.
    pub fn deinit(self: *DrainedAttachments, allocator: Allocator) void {
        for (self.items) |*item| item.deinit(allocator);
        if (self.items.len > 0) allocator.free(self.items);
        for (self.drain_files) |p| allocator.free(p);
        if (self.drain_files.len > 0) allocator.free(self.drain_files);
        self.* = .{};
    }
};

/// Unlinks each committed `.drain.*.jsonl` file on disk and frees its owned path string.
/// Callers storing paths in a list/slice should clear it immediately afterward without re-freeing elements.
pub fn deleteDrainFiles(allocator: Allocator, io: Io, paths: []const []u8) void {
    for (paths) |p| {
        deleteFileAuto(io, p);
        allocator.free(p);
    }
}

fn pathSliceContains(haystack: []const []u8, needle: []const u8) bool {
    for (haystack) |p| {
        if (std.mem.eql(u8, p, needle)) return true;
    }
    return false;
}

fn isOrphanedDrainFilename(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "attachments.drain.") and
        std.mem.endsWith(u8, name, ".jsonl") and
        name.len > "attachments.drain..jsonl".len;
}

fn hasOrphanedDrainFiles(io: Io, state_dir: []const u8) bool {
    var dir = (if (std.fs.path.isAbsolute(state_dir))
        Io.Dir.openDirAbsolute(io, state_dir, .{ .iterate = true })
    else
        Io.Dir.cwd().openDir(io, state_dir, .{ .iterate = true })) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if ((ent.kind == .file or ent.kind == .unknown) and isOrphanedDrainFilename(ent.name)) {
            return true;
        }
    }
    return false;
}

fn collectOrphanedDrainFiles(
    allocator: Allocator,
    io: Io,
    state_dir: []const u8,
    skip_paths: []const []u8,
    out: *std.ArrayList([]u8),
) !void {
    var dir = (if (std.fs.path.isAbsolute(state_dir))
        Io.Dir.openDirAbsolute(io, state_dir, .{ .iterate = true })
    else
        Io.Dir.cwd().openDir(io, state_dir, .{ .iterate = true })) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if ((ent.kind == .file or ent.kind == .unknown) and isOrphanedDrainFilename(ent.name)) {
            const dup = try allocator.dupe(u8, ent.name);
            errdefer allocator.free(dup);
            try names.append(allocator, dup);
        }
    }

    std.sort.insertion([]const u8, names.items, {}, lessThanStr);

    try out.ensureUnusedCapacity(allocator, names.items.len);
    for (names.items) |name| {
        const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ state_dir, name });
        if (pathSliceContains(skip_paths, full)) {
            allocator.free(full);
            continue;
        }
        out.appendAssumeCapacity(full);
    }
}

pub fn drainPendingAttachments(allocator: Allocator, io: Io, session_dir: []const u8) !DrainedAttachments {
    return drainPendingAttachmentsExcluding(allocator, io, session_dir, &.{});
}

pub fn drainPendingAttachmentsExcluding(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    skip_paths: []const []u8,
) !DrainedAttachments {
    const clean_dir = std.mem.trimEnd(u8, session_dir, "/");
    const state_dir = try std.fmt.allocPrint(allocator, "{s}/.state", .{clean_dir});
    defer allocator.free(state_dir);
    const qpath = try std.fmt.allocPrint(allocator, "{s}/attachments.jsonl", .{state_dir});
    defer allocator.free(qpath);
    const lock_path = try std.fmt.allocPrint(allocator, "{s}/attachments.lock", .{state_dir});
    defer allocator.free(lock_path);

    // Avoid creating `.state/attachments.lock` when neither queue, lock, nor orphaned drain files exist
    // (preserves zero-file `.ephemeral` sessions while remaining race-free with `enqueueAttachment`).
    if (!fileExists(io, qpath) and !fileExists(io, lock_path) and !hasOrphanedDrainFiles(io, state_dir)) {
        return .{};
    }

    var lk = try FileLock.acquire(io, lock_path);
    defer lk.release();

    var drain_files: std.ArrayList([]u8) = .empty;
    var drain_files_owned = true;
    defer if (drain_files_owned) {
        for (drain_files.items) |p| allocator.free(p);
        drain_files.deinit(allocator);
    };

    // Sweep any orphaned `attachments.drain.*.jsonl` files left behind by a prior crash FIRST
    // so older attachments are delivered ahead of newly enqueued ones.
    try collectOrphanedDrainFiles(allocator, io, state_dir, skip_paths, &drain_files);

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const fresh_drain_path = try std.fmt.allocPrint(allocator, "{s}/attachments.drain.{s}.jsonl", .{ state_dir, &rand_hex });
    var owns_fresh_path = true;
    defer if (owns_fresh_path) allocator.free(fresh_drain_path);

    // Keep `.drain.*.jsonl` files on disk until callers commit them via `deleteDrainFiles`
    // after persisting `transcript.json`. On read/OOM/operational error here, restore any newly
    // renamed `fresh_drain_path` back to `qpath` (best-effort) and leave orphaned drain files intact.
    var renamed_fresh = false;
    var drained_ok = false;
    errdefer if (!drained_ok and renamed_fresh) {
        if (!fileExists(io, qpath)) {
            renameAuto(io, fresh_drain_path, qpath) catch {};
        }
    };

    if (renameAuto(io, qpath, fresh_drain_path)) |_| {
        renamed_fresh = true;
        try drain_files.append(allocator, fresh_drain_path);
        owns_fresh_path = false;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    if (drain_files.items.len == 0) {
        return .{};
    }

    const blobs_dir = try std.fmt.allocPrint(allocator, "{s}/blobs", .{state_dir});
    defer allocator.free(blobs_dir);
    const blobs_real: ?[:0]u8 = Io.Dir.cwd().realPathFileAlloc(io, blobs_dir, allocator) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => return err,
    };
    defer if (blobs_real) |br| allocator.free(br);

    var out: std.ArrayList(PendingAttachment) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }

    const expected_blobs_root = blobs_real orelse {
        drained_ok = true;
        for (drain_files.items) |dp| deleteFileAuto(io, dp);
        return .{};
    };

    const blobs_dir_norm: ?[]u8 = if (std.fs.path.isAbsolute(blobs_dir))
        try normalizeAbsPathLexical(allocator, blobs_dir)
    else
        null;
    defer if (blobs_dir_norm) |bn| allocator.free(bn);

    for (drain_files.items) |dp| {
        const raw = readFileAllocAuto(allocator, io, dp, 4 * 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer allocator.free(raw);

        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var parsed = json_util.parse(allocator, line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer parsed.deinit();
            if (parsed.value != .object) continue;

            const blob_path = json_util.getString(parsed.value, "blob_path") orelse continue;
            if (blob_path.len == 0 or std.mem.indexOfScalar(u8, blob_path, 0) != null) continue;
            const blob_real = Io.Dir.cwd().realPathFileAlloc(io, blob_path, allocator) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.NameTooLong, error.BadPathName, error.SymLinkLoop => continue,
                error.AccessDenied => {
                    if (std.fs.path.isAbsolute(blob_path)) {
                        const norm = try normalizeAbsPathLexical(allocator, blob_path);
                        defer allocator.free(norm);
                        const lex_in_blobs = isPathStrictlyWithinDir(norm, expected_blobs_root) or
                            (blobs_dir_norm != null and isPathStrictlyWithinDir(norm, blobs_dir_norm.?));
                        if (!lex_in_blobs) continue;
                    }
                    return error.AccessDenied;
                },
                else => return err,
            };
            defer allocator.free(blob_real);
            if (!isPathStrictlyWithinDir(blob_real, expected_blobs_root)) continue;

            const orig_path = json_util.getString(parsed.value, "orig_path") orelse "";
            const media_type = json_util.getString(parsed.value, "media_type") orelse "";

            const bp = try allocator.dupe(u8, blob_path);
            errdefer allocator.free(bp);
            const op = try allocator.dupe(u8, orig_path);
            errdefer allocator.free(op);
            const mt = try allocator.dupe(u8, media_type);
            errdefer allocator.free(mt);

            try out.append(allocator, .{
                .blob_path = bp,
                .orig_path = op,
                .media_type = mt,
            });
        }
    }

    if (out.items.len == 0) {
        drained_ok = true;
        for (drain_files.items) |dp| deleteFileAuto(io, dp);
        return .{};
    }

    const items = try out.toOwnedSlice(allocator);
    errdefer {
        for (items) |*item| item.deinit(allocator);
        allocator.free(items);
    }
    const owned_drain_files = try drain_files.toOwnedSlice(allocator);
    drain_files_owned = false;
    drained_ok = true;
    return .{
        .items = items,
        .drain_files = owned_drain_files,
    };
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

    const fpath = try std.fmt.allocPrint(gpa, "{s}/state.json", .{tmp_root});
    defer gpa.free(fpath);
    try std.testing.expect(statFileSig(io, fpath) == null);

    try writeFileAtomicOpts(gpa, io, fpath, "{\"v\":1}\n", false, false);
    const sig1 = statFileSig(io, fpath).?;
    const sig1_again = statFileSig(io, fpath).?;
    try std.testing.expect(sig1.eql(sig1_again));
    try std.testing.expect(sig1.ctime_ns > 0);
    try std.testing.expectEqual(@as(u64, 8), sig1.size);

    try writeFileAtomicOpts(gpa, io, fpath, "{\"v\":2,\"extra\":true}\n", false, false);
    const sig2 = statFileSig(io, fpath).?;
    try std.testing.expect(!sig1.eql(sig2));
    try std.testing.expectEqual(@as(u64, 21), sig2.size);

    const content = try readFileAllocAuto(gpa, io, fpath, 4096);
    defer gpa.free(content);
    try std.testing.expectEqualStrings("{\"v\":2,\"extra\":true}\n", content);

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

    {
        var ah3 = try AppendHandle.open(io, log_path);
        defer ah3.close(io);
        try ah3.append(io, "{\"n\":4}\n");
        const tf = try createFileAuto(io, log_path, .{ .truncate = true, .read = false });
        tf.close(io);
        try ah3.append(io, "{\"after_trunc\":true}\n");
    }
    const trunc_raw = try readFileAllocAuto(gpa, io, log_path, 4096);
    defer gpa.free(trunc_raw);
    try std.testing.expectEqualStrings("{\"after_trunc\":true}\n", trunc_raw);
}

test "store pure-Zig gitRoot handles normal repo, worktree .git file, trailing slash, non-git dir, and UTF-8 safe skill slicing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-store-gitroot-{s}", .{&rh});
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const normal_repo = try std.fmt.allocPrint(gpa, "{s}/normal_repo", .{tmp_root});
    defer gpa.free(normal_repo);
    const normal_git = try std.fmt.allocPrint(gpa, "{s}/.git", .{normal_repo});
    defer gpa.free(normal_git);
    const normal_sub = try std.fmt.allocPrint(gpa, "{s}/src/deep/", .{normal_repo});
    defer gpa.free(normal_sub);
    try ensureDir(io, normal_git);
    try ensureDir(io, normal_sub);

    const normal_repo_real = try Io.Dir.cwd().realPathFileAlloc(io, normal_repo, gpa);
    defer gpa.free(normal_repo_real);
    const found_normal = gitRoot(gpa, io, normal_sub) orelse return error.TestExpectedEqual;
    defer gpa.free(found_normal);
    try std.testing.expectEqualStrings(normal_repo_real, found_normal);

    const cwd_real = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd_real);
    const gr_dot = gitRoot(gpa, io, ".");
    defer if (gr_dot) |p| gpa.free(p);
    const gr_cwd = gitRoot(gpa, io, cwd_real);
    defer if (gr_cwd) |p| gpa.free(p);
    if (gr_cwd) |expected| {
        try std.testing.expect(gr_dot != null);
        try std.testing.expectEqualStrings(expected, gr_dot.?);
    } else {
        try std.testing.expect(gr_dot == null);
    }

    const normal_sub_real = try Io.Dir.cwd().realPathFileAlloc(io, normal_sub, gpa);
    defer gpa.free(normal_sub_real);
    const rel_sub = try std.fs.path.relativeAlloc(gpa, cwd_real, null, cwd_real, normal_sub_real);
    defer gpa.free(rel_sub);
    try std.testing.expect(!std.fs.path.isAbsolute(rel_sub));
    const found_rel = gitRoot(gpa, io, rel_sub) orelse return error.TestExpectedEqual;
    defer gpa.free(found_rel);
    try std.testing.expectEqualStrings(normal_repo_real, found_rel);

    if (comptime isPosixFs()) {
        const link_path = try std.fmt.allocPrint(gpa, "{s}/symlink_to_sub", .{tmp_root});
        defer gpa.free(link_path);
        try Io.Dir.symLinkAbsolute(io, normal_sub, link_path, .{ .is_directory = true });
        const found_link = gitRoot(gpa, io, link_path) orelse return error.TestExpectedEqual;
        defer gpa.free(found_link);
        try std.testing.expectEqualStrings(normal_repo_real, found_link);
    }

    const wt_repo = try std.fmt.allocPrint(gpa, "{s}/wt_repo", .{tmp_root});
    defer gpa.free(wt_repo);
    const wt_git = try std.fmt.allocPrint(gpa, "{s}/.git", .{wt_repo});
    defer gpa.free(wt_git);
    const wt_sub = try std.fmt.allocPrint(gpa, "{s}/pkg/nested", .{wt_repo});
    defer gpa.free(wt_sub);
    try ensureDir(io, wt_sub);
    try writeFileAtomicOpts(gpa, io, wt_git, "gitdir: /tmp/fake-bare/.git/worktrees/wt\n", false, false);

    const wt_repo_real = try Io.Dir.cwd().realPathFileAlloc(io, wt_repo, gpa);
    defer gpa.free(wt_repo_real);
    const found_wt = gitRoot(gpa, io, wt_sub) orelse return error.TestExpectedEqual;
    defer gpa.free(found_wt);
    try std.testing.expectEqualStrings(wt_repo_real, found_wt);

    const plain_dir = try std.fmt.allocPrint(gpa, "{s}/not_a_repo/sub", .{tmp_root});
    defer gpa.free(plain_dir);
    try ensureDir(io, plain_dir);
    try std.testing.expect(gitRoot(gpa, io, plain_dir) == null);
    try std.testing.expect(gitRoot(gpa, io, "") == null);

    const home_dir = try std.fmt.allocPrint(gpa, "{s}/home", .{tmp_root});
    defer gpa.free(home_dir);
    const skill_path = try std.fmt.allocPrint(gpa, "{s}/skills/unicode-skill/SKILL.md", .{home_dir});
    defer gpa.free(skill_path);
    var desc_buf: std.ArrayList(u8) = .empty;
    defer desc_buf.deinit(gpa);
    try desc_buf.appendSlice(gpa, "---\nname: unicode-skill\ndescription: ");
    try desc_buf.appendNTimes(gpa, 'a', 498);
    try desc_buf.appendSlice(gpa, "🚀tail\n---\nbody\n");
    try writeFileAtomicOpts(gpa, io, skill_path, desc_buf.items, false, false);

    const skills = try discoverSkills(gpa, io, home_dir, plain_dir, null, false);
    defer {
        for (skills) |*s| s.deinit(gpa);
        gpa.free(skills);
    }
    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(skills[0].description));
    try std.testing.expectEqual(@as(usize, 498), skills[0].description.len);
}

test "store content-addressed attachment blobs, dedup, immutability, and pending queue drain" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-store-blobs-{s}", .{&rh});
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const session_dir = try std.fmt.allocPrint(gpa, "{s}/sess", .{tmp_root});
    defer gpa.free(session_dir);
    const work_dir = try std.fmt.allocPrint(gpa, "{s}/work", .{tmp_root});
    defer gpa.free(work_dir);
    try ensureDir(io, session_dir);
    try ensureDir(io, work_dir);

    // Minimal PNG header (32x16)
    const png_bytes = [_]u8{
        0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A, // PNG signature
        0x00, 0x00, 0x00, 0x0D, // IHDR length
        'I', 'H', 'D', 'R', // IHDR type
        0x00, 0x00, 0x00, 0x20, // width = 32
        0x00, 0x00, 0x00, 0x10, // height = 16
        0x08, 0x02, 0x00, 0x00, 0x00, // bit depth/color/etc.
    };

    const img1 = try std.fmt.allocPrint(gpa, "{s}/shot.png", .{work_dir});
    defer gpa.free(img1);
    const img2 = try std.fmt.allocPrint(gpa, "{s}/duplicate.png", .{work_dir});
    defer gpa.free(img2);
    const txt_file = try std.fmt.allocPrint(gpa, "{s}/note.txt", .{work_dir});
    defer gpa.free(txt_file);

    try writeFileAtomicOpts(gpa, io, img1, &png_bytes, false, false);
    try writeFileAtomicOpts(gpa, io, img2, &png_bytes, false, false);
    try writeFileAtomicOpts(gpa, io, txt_file, "not an image\n", false, false);

    var blob1 = try storeAttachmentBlob(gpa, io, session_dir, "shot.png", work_dir, 4_000_000);
    defer blob1.deinit(gpa);
    try std.testing.expectEqualStrings("image/png", blob1.media_type);
    try std.testing.expectEqual(@as(usize, png_bytes.len), blob1.bytes_len);
    try std.testing.expectEqual(@as(?u32, 32), blob1.width);
    try std.testing.expectEqual(@as(?u32, 16), blob1.height);
    try std.testing.expect(std.mem.endsWith(u8, blob1.blob_path, ".png"));
    try std.testing.expect(std.mem.indexOf(u8, blob1.blob_path, &blob1.sha256_hex) != null);

    var blob2 = try storeAttachmentBlob(gpa, io, session_dir, img2, work_dir, 4_000_000);
    defer blob2.deinit(gpa);
    try std.testing.expectEqualStrings(blob1.blob_path, blob2.blob_path);
    try std.testing.expectEqualStrings(&blob1.sha256_hex, &blob2.sha256_hex);

    try writeFileAtomicOpts(gpa, io, img1, "mutated content", false, false);
    deleteFileAuto(io, img2);
    const persisted = try readFileAllocAuto(gpa, io, blob1.blob_path, 4096);
    defer gpa.free(persisted);
    try std.testing.expectEqualSlices(u8, &png_bytes, persisted);

    try std.testing.expectError(error.ImageTooLarge, storeAttachmentBlob(gpa, io, session_dir, blob1.blob_path, work_dir, 10));
    try std.testing.expectError(error.UnsupportedImageFormat, storeAttachmentBlob(gpa, io, session_dir, "note.txt", work_dir, 4_000_000));
    try std.testing.expectError(error.InvalidPath, storeAttachmentBlob(gpa, io, session_dir, "bad\x00.png", work_dir, 4_000_000));

    var empty_before = try drainPendingAttachments(gpa, io, session_dir);
    defer empty_before.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), empty_before.items.len);
    try std.testing.expectEqual(@as(usize, 0), empty_before.drain_files.len);

    try enqueueAttachment(gpa, io, session_dir, blob1.blob_path, "shot.png", blob1.media_type);
    try enqueueAttachment(gpa, io, session_dir, blob2.blob_path, "dir/\"quoted\".png", blob2.media_type);

    var drained = try drainPendingAttachments(gpa, io, session_dir);
    defer drained.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), drained.items.len);
    try std.testing.expectEqual(@as(usize, 1), drained.drain_files.len);
    try std.testing.expect(fileExists(io, drained.drain_files[0]));
    try std.testing.expectEqualStrings(blob1.blob_path, drained.items[0].blob_path);
    try std.testing.expectEqualStrings("shot.png", drained.items[0].orig_path);
    try std.testing.expectEqualStrings("image/png", drained.items[0].media_type);
    try std.testing.expectEqualStrings("dir/\"quoted\".png", drained.items[1].orig_path);
    drained.commitDrainFiles(gpa, io);

    var drained_again = try drainPendingAttachments(gpa, io, session_dir);
    defer drained_again.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), drained_again.items.len);
}

test "loadImageBlob confines paths, flags immutable blobs, drops forged drain entries, and rejects FIFOs non-blockingly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-store-imgsec-{s}", .{&rh});
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const session_dir = try std.fmt.allocPrint(gpa, "{s}/sess", .{tmp_root});
    defer gpa.free(session_dir);
    const work_dir = try std.fmt.allocPrint(gpa, "{s}/work", .{tmp_root});
    defer gpa.free(work_dir);
    const outside_dir = try std.fmt.allocPrint(gpa, "{s}/outside", .{tmp_root});
    defer gpa.free(outside_dir);
    try ensureDir(io, session_dir);
    try ensureDir(io, work_dir);
    try ensureDir(io, outside_dir);

    const png_bytes = [_]u8{
        0x89, 'P',  'N',  'G',  0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x08,
        0x08, 0x02, 0x00, 0x00, 0x00,
    };

    const work_img = try std.fmt.allocPrint(gpa, "{s}/ok.png", .{work_dir});
    defer gpa.free(work_img);
    const outside_img = try std.fmt.allocPrint(gpa, "{s}/secret.png", .{outside_dir});
    defer gpa.free(outside_img);
    const work_txt = try std.fmt.allocPrint(gpa, "{s}/plain.txt", .{work_dir});
    defer gpa.free(work_txt);

    try writeFileAtomicOpts(gpa, io, work_img, &png_bytes, false, false);
    try writeFileAtomicOpts(gpa, io, outside_img, &png_bytes, false, false);
    try writeFileAtomicOpts(gpa, io, work_txt, "definitely not an image file", false, false);

    var stored = try storeAttachmentBlob(gpa, io, session_dir, "ok.png", work_dir, DEFAULT_MAX_ATTACHMENT_BYTES);
    defer stored.deinit(gpa);

    var ctx = ImageLoaderCtx{
        .io = io,
        .workdir = work_dir,
        .session_dir = session_dir,
    };

    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const res = loadImageBlob(@ptrCast(&ctx), arena.allocator(), "ok.png");
        switch (res) {
            .ok => |img| {
                try std.testing.expectEqualStrings("image/png", img.media_type);
                try std.testing.expect(!img.is_immutable_blob);
            },
            .unavailable => return error.TestExpectedEqual,
        }
    }

    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const res = loadImageBlob(@ptrCast(&ctx), arena.allocator(), stored.blob_path);
        switch (res) {
            .ok => |img| {
                try std.testing.expectEqualStrings("image/png", img.media_type);
                try std.testing.expect(img.is_immutable_blob);
            },
            .unavailable => return error.TestExpectedEqual,
        }
    }

    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const res_out = loadImageBlob(@ptrCast(&ctx), arena.allocator(), outside_img);
        try std.testing.expect(res_out == .unavailable);
        try std.testing.expect(std.mem.indexOf(u8, res_out.unavailable, "outside workdir") != null);

        const res_trav = loadImageBlob(@ptrCast(&ctx), arena.allocator(), "../outside/secret.png");
        try std.testing.expect(res_trav == .unavailable);
        try std.testing.expect(std.mem.indexOf(u8, res_trav.unavailable, "outside workdir") != null);

        const res_txt = loadImageBlob(@ptrCast(&ctx), arena.allocator(), "plain.txt");
        try std.testing.expect(res_txt == .unavailable);
    }

    if (comptime isPosixFs()) {
        const esc_link = try std.fmt.allocPrint(gpa, "{s}/escape.png", .{work_dir});
        defer gpa.free(esc_link);
        try Io.Dir.symLinkAbsolute(io, outside_img, esc_link, .{});
        {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const res_sym = loadImageBlob(@ptrCast(&ctx), arena.allocator(), "escape.png");
            try std.testing.expect(res_sym == .unavailable);
            try std.testing.expect(std.mem.indexOf(u8, res_sym.unavailable, "outside workdir") != null);
        }

        const fifo_path = try std.fmt.allocPrint(gpa, "{s}/trap.fifo", .{work_dir});
        defer gpa.free(fifo_path);
        var mk_child = try std.process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", "mkfifo \"$1\"", "--", fifo_path },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const mk_term = try mk_child.wait(io);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, mk_term);

        try std.testing.expectError(
            error.InvalidImageFile,
            storeAttachmentBlob(gpa, io, session_dir, fifo_path, work_dir, DEFAULT_MAX_ATTACHMENT_BYTES),
        );
        {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const res_fifo = loadImageBlob(@ptrCast(&ctx), arena.allocator(), "trap.fifo");
            try std.testing.expect(res_fifo == .unavailable);
        }
    }

    try enqueueAttachment(gpa, io, session_dir, outside_img, "forged.png", "image/png");
    try enqueueAttachment(gpa, io, session_dir, stored.blob_path, "legit.png", "image/png");
    var drained = try drainPendingAttachments(gpa, io, session_dir);
    defer drained.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), drained.items.len);
    try std.testing.expectEqualStrings(stored.blob_path, drained.items[0].blob_path);
    try std.testing.expectEqualStrings("legit.png", drained.items[0].orig_path);
    drained.commitDrainFiles(gpa, io);
}

test "forkSession copies .state/blobs with 0700/0600 modes, rewrites transcript.json paths, and passes loadImageBlob" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-store-fork-blobs-{s}", .{&rh});
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const home_dir = try std.fmt.allocPrint(gpa, "{s}/home", .{tmp_root});
    defer gpa.free(home_dir);
    const work_dir = try std.fmt.allocPrint(gpa, "{s}/work", .{tmp_root});
    defer gpa.free(work_dir);
    const empty_work_dir = try std.fmt.allocPrint(gpa, "{s}/empty_work", .{tmp_root});
    defer gpa.free(empty_work_dir);
    try ensureDir(io, home_dir);
    try ensureDir(io, work_dir);
    try ensureDir(io, empty_work_dir);

    const src_session = try createSessionDir(gpa, io, home_dir, work_dir, false, "{\"provider\":\"openai-responses\",\"model\":\"gpt-6.2-sol\"}\n");
    defer gpa.free(src_session);

    const png_bytes = [_]u8{
        0x89, 'P',  'N',  'G',  0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x00, 0x10, // width = 16
        0x00, 0x00, 0x00, 0x0C, // height = 12
        0x08, 0x02, 0x00, 0x00,
        0x00,
    };
    const orig_img = try std.fmt.allocPrint(gpa, "{s}/chart.png", .{work_dir});
    defer gpa.free(orig_img);
    try writeFileAtomicOpts(gpa, io, orig_img, &png_bytes, false, false);

    var stored = try storeAttachmentBlob(gpa, io, src_session, "chart.png", work_dir, DEFAULT_MAX_ATTACHMENT_BYTES);
    defer stored.deinit(gpa);

    const stored_real = try Io.Dir.cwd().realPathFileAlloc(io, stored.blob_path, gpa);
    defer gpa.free(stored_real);

    const transcript_content = try std.fmt.allocPrint(
        gpa,
        "[{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"image\",\"path\":\"{s}\"}},{{\"type\":\"image\",\"path\":\"{s}\"}}]}}]\n",
        .{ stored.blob_path, stored_real },
    );
    defer gpa.free(transcript_content);

    const src_tx_path = try std.fmt.allocPrint(gpa, "{s}/transcript.json", .{src_session});
    defer gpa.free(src_tx_path);
    try writeFileAtomicOpts(gpa, io, src_tx_path, transcript_content, false, false);

    const src_last_good = try std.fmt.allocPrint(gpa, "{s}/.state/transcript.last_good.json", .{src_session});
    defer gpa.free(src_last_good);
    try writeFileAtomicOpts(gpa, io, src_last_good, transcript_content, false, false);

    const forked_session = try forkSession(gpa, io, home_dir, src_session);
    defer gpa.free(forked_session);

    const blob_name = std.fs.path.basename(stored.blob_path);
    const forked_blobs_dir = try std.fmt.allocPrint(gpa, "{s}/.state/blobs", .{forked_session});
    defer gpa.free(forked_blobs_dir);
    const forked_blob_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ forked_blobs_dir, blob_name });
    defer gpa.free(forked_blob_path);

    const copied_bytes = try readFileAllocAuto(gpa, io, forked_blob_path, 4096);
    defer gpa.free(copied_bytes);
    try std.testing.expectEqualSlices(u8, &png_bytes, copied_bytes);

    if (comptime isPosixFs()) {
        const dir_st = try Io.Dir.cwd().statFile(io, forked_blobs_dir, .{});
        try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(dir_st.permissions.toMode() & 0o777)));
        const file_st = try Io.Dir.cwd().statFile(io, forked_blob_path, .{});
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(file_st.permissions.toMode() & 0o777)));
    }

    const forked_tx_path = try std.fmt.allocPrint(gpa, "{s}/transcript.json", .{forked_session});
    defer gpa.free(forked_tx_path);
    const forked_tx_raw = try readFileAllocAuto(gpa, io, forked_tx_path, 64 * 1024);
    defer gpa.free(forked_tx_raw);

    var parsed = try json_util.parse(gpa, forked_tx_raw);
    defer parsed.deinit();
    const content_arr = parsed.value.array.items[0].object.get("content").?.array.items;
    const rewritten_path_0 = json_util.getString(content_arr[0], "path").?;
    const rewritten_path_1 = json_util.getString(content_arr[1], "path").?;
    try std.testing.expectEqualStrings(forked_blob_path, rewritten_path_0);
    try std.testing.expectEqualStrings(forked_blob_path, rewritten_path_1);

    const forked_lg_path = try std.fmt.allocPrint(gpa, "{s}/.state/transcript.last_good.json", .{forked_session});
    defer gpa.free(forked_lg_path);
    const forked_lg_raw = try readFileAllocAuto(gpa, io, forked_lg_path, 64 * 1024);
    defer gpa.free(forked_lg_raw);
    try std.testing.expect(std.mem.indexOf(u8, forked_lg_raw, forked_blob_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, forked_lg_raw, stored.blob_path) == null);

    var fork_ctx = ImageLoaderCtx{
        .io = io,
        .workdir = empty_work_dir,
        .session_dir = forked_session,
    };
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const ok_res = loadImageBlob(@ptrCast(&fork_ctx), arena.allocator(), rewritten_path_0);
        switch (ok_res) {
            .ok => |img| {
                try std.testing.expectEqualStrings("image/png", img.media_type);
                try std.testing.expect(img.is_immutable_blob);
            },
            .unavailable => return error.TestExpectedEqual,
        }

        const old_res = loadImageBlob(@ptrCast(&fork_ctx), arena.allocator(), stored.blob_path);
        try std.testing.expect(old_res == .unavailable);
    }
}

test "storeAttachmentBlob parses WebP (VP8X, VP8L, VP8) dimensions via core.transcript.imageDimsFromBytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-store-webp-{s}", .{&rh});
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }
    const sess_dir = try std.fmt.allocPrint(gpa, "{s}/sess", .{tmp_root});
    defer gpa.free(sess_dir);
    try ensureDir(io, sess_dir);

    // 1. VP8X WebP (640x480 -> w-1 = 639 = 0x00027F, h-1 = 479 = 0x0001DF)
    const vp8x_bytes = [_]u8{
        'R',  'I',  'F',  'F',
        0x16, 0x00, 0x00, 0x00,
        'W',  'E',  'B',  'P',
        'V',  'P',  '8',  'X',
        0x0A, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x7F, 0x02, 0x00, // width - 1 = 639
        0xDF, 0x01, 0x00, // height - 1 = 479
    };
    const vp8x_path = try std.fmt.allocPrint(gpa, "{s}/ext.webp", .{tmp_root});
    defer gpa.free(vp8x_path);
    try writeFileAtomicOpts(gpa, io, vp8x_path, &vp8x_bytes, false, false);

    var b_vp8x = try storeAttachmentBlob(gpa, io, sess_dir, vp8x_path, tmp_root, DEFAULT_MAX_ATTACHMENT_BYTES);
    defer b_vp8x.deinit(gpa);
    try std.testing.expectEqualStrings("image/webp", b_vp8x.media_type);
    try std.testing.expect(std.mem.endsWith(u8, b_vp8x.blob_path, ".webp"));
    try std.testing.expectEqual(@as(?u32, 640), b_vp8x.width);
    try std.testing.expectEqual(@as(?u32, 480), b_vp8x.height);

    // 2. VP8L lossless WebP (120x80 -> bits = (119) | (79 << 14))
    const vp8l_bits: u32 = (120 - 1) | ((80 - 1) << 14);
    var vp8l_bytes = [_]u8{
        'R',  'I',  'F',  'F',
        0x11, 0x00, 0x00, 0x00,
        'W',  'E',  'B',  'P',
        'V',  'P',  '8',  'L',
        0x05, 0x00, 0x00, 0x00,
        0x2F, 0x00, 0x00, 0x00,
        0x00,
    };
    std.mem.writeInt(u32, vp8l_bytes[21..25], vp8l_bits, .little);
    const vp8l_path = try std.fmt.allocPrint(gpa, "{s}/lossless.webp", .{tmp_root});
    defer gpa.free(vp8l_path);
    try writeFileAtomicOpts(gpa, io, vp8l_path, &vp8l_bytes, false, false);

    var b_vp8l = try storeAttachmentBlob(gpa, io, sess_dir, vp8l_path, tmp_root, DEFAULT_MAX_ATTACHMENT_BYTES);
    defer b_vp8l.deinit(gpa);
    try std.testing.expectEqualStrings("image/webp", b_vp8l.media_type);
    try std.testing.expectEqual(@as(?u32, 120), b_vp8l.width);
    try std.testing.expectEqual(@as(?u32, 80), b_vp8l.height);

    // 3. VP8 lossy WebP (320x240)
    const vp8_bytes = [_]u8{
        'R',  'I',  'F',  'F',
        0x16, 0x00, 0x00, 0x00,
        'W',  'E',  'B',  'P',
        'V',  'P',  '8',  ' ',
        0x0A, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, // frame tag
        0x9D, 0x01, 0x2A, // VP8 start code
        0x40, 0x01, // width = 320
        0xF0, 0x00, // height = 240
    };
    const vp8_path = try std.fmt.allocPrint(gpa, "{s}/lossy.webp", .{tmp_root});
    defer gpa.free(vp8_path);
    try writeFileAtomicOpts(gpa, io, vp8_path, &vp8_bytes, false, false);

    var b_vp8 = try storeAttachmentBlob(gpa, io, sess_dir, vp8_path, tmp_root, DEFAULT_MAX_ATTACHMENT_BYTES);
    defer b_vp8.deinit(gpa);
    try std.testing.expectEqualStrings("image/webp", b_vp8.media_type);
    try std.testing.expectEqual(@as(?u32, 320), b_vp8.width);
    try std.testing.expectEqual(@as(?u32, 240), b_vp8.height);
}

test "store buildContextBlockForSession, parseShellModeFromConfigJson, and findServicePreset" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(@as(usize, 10), SERVICE_PRESETS.len);

    const openai_p = findServicePreset("openai").?;
    try std.testing.expectEqualStrings("OpenAI", openai_p.label);
    try std.testing.expectEqual(pmod.ProviderKind.openai_responses, openai_p.provider);
    try std.testing.expectEqual(core.harness.AuthMode.api_key, openai_p.default_auth);
    try std.testing.expectEqualStrings("OPENAI_API_KEY", openai_p.api_key_env);
    try std.testing.expectEqualStrings("https://api.openai.com/v1", openai_p.api_base);
    try std.testing.expectEqualStrings("gpt-6.2-sol", openai_p.default_model);
    try std.testing.expect(openai_p.default_effort == null);

    const chatgpt_p = findServicePreset("ChatGPT").?;
    try std.testing.expectEqualStrings("ChatGPT", chatgpt_p.label);
    try std.testing.expectEqual(pmod.ProviderKind.openai_responses, chatgpt_p.provider);
    try std.testing.expectEqual(core.harness.AuthMode.chatgpt, chatgpt_p.default_auth);
    try std.testing.expectEqualStrings("", chatgpt_p.api_key_env);
    try std.testing.expectEqualStrings("https://api.openai.com/v1", chatgpt_p.api_base);
    try std.testing.expectEqualStrings("gpt-6.2-sol", chatgpt_p.default_model);
    try std.testing.expect(chatgpt_p.default_effort == null);

    const codex_p = findServicePreset("codex").?;
    try std.testing.expectEqualStrings("Codex", codex_p.label);
    try std.testing.expectEqual(pmod.ProviderKind.openai_responses, codex_p.provider);
    try std.testing.expectEqual(core.harness.AuthMode.codex, codex_p.default_auth);
    try std.testing.expectEqualStrings("", codex_p.api_key_env);
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex", codex_p.api_base);
    try std.testing.expectEqualStrings("gpt-6.2-sol", codex_p.default_model);
    try std.testing.expect(codex_p.default_effort == null);

    const xai_p = findServicePreset("XAI").?;
    try std.testing.expectEqualStrings("xai", xai_p.name);
    try std.testing.expectEqualStrings("xAI", xai_p.label);
    try std.testing.expectEqual(pmod.ProviderKind.openai_responses, xai_p.provider);
    try std.testing.expectEqual(core.harness.AuthMode.api_key, xai_p.default_auth);
    try std.testing.expectEqualStrings("XAI_API_KEY", xai_p.api_key_env);
    try std.testing.expectEqualStrings("https://api.x.ai/v1", xai_p.api_base);
    try std.testing.expectEqualStrings("grok-4.7-build-fast", xai_p.default_model);
    try std.testing.expectEqualStrings("high", xai_p.default_effort.?);

    const grok_p = findServicePreset("grok").?;
    try std.testing.expectEqualStrings("grok", grok_p.name);
    try std.testing.expectEqualStrings("Grok", grok_p.label);
    try std.testing.expectEqual(pmod.ProviderKind.openai_responses, grok_p.provider);
    try std.testing.expectEqual(core.harness.AuthMode.grok, grok_p.default_auth);
    try std.testing.expectEqualStrings("", grok_p.api_key_env);
    try std.testing.expectEqualStrings("https://api.x.ai/v1", grok_p.api_base);
    try std.testing.expectEqualStrings("grok-4.7-build-fast", grok_p.default_model);
    try std.testing.expectEqualStrings("high", grok_p.default_effort.?);

    const anth_p = findServicePreset("ANTHROPIC").?;
    try std.testing.expectEqualStrings("Anthropic", anth_p.label);
    try std.testing.expectEqual(pmod.ProviderKind.anthropic, anth_p.provider);
    try std.testing.expectEqual(core.harness.AuthMode.api_key, anth_p.default_auth);
    try std.testing.expectEqualStrings("ANTHROPIC_API_KEY", anth_p.api_key_env);
    try std.testing.expectEqualStrings("https://api.anthropic.com", anth_p.api_base);
    try std.testing.expectEqualStrings("claude-opus-5-6", anth_p.default_model);
    try std.testing.expectEqualStrings("medium", anth_p.default_effort.?);

    const claude_p = findServicePreset("claude").?;
    try std.testing.expectEqualStrings("Claude", claude_p.label);
    try std.testing.expectEqual(pmod.ProviderKind.anthropic, claude_p.provider);
    try std.testing.expectEqual(core.harness.AuthMode.claude, claude_p.default_auth);
    try std.testing.expectEqualStrings("", claude_p.api_key_env);
    try std.testing.expectEqualStrings("https://api.anthropic.com", claude_p.api_base);
    try std.testing.expectEqualStrings("claude-opus-5-6", claude_p.default_model);
    try std.testing.expectEqualStrings("medium", claude_p.default_effort.?);

    const or_p = findServicePreset("openrouter").?;
    try std.testing.expectEqualStrings("OpenRouter", or_p.label);
    try std.testing.expectEqual(pmod.ProviderKind.openai_chat, or_p.provider);
    try std.testing.expectEqual(core.harness.AuthMode.api_key, or_p.default_auth);
    try std.testing.expectEqualStrings("OPENROUTER_API_KEY", or_p.api_key_env);
    try std.testing.expectEqualStrings("https://openrouter.ai/api/v1", or_p.api_base);
    try std.testing.expectEqualStrings("anthropic/claude-opus-5.6", or_p.default_model);
    try std.testing.expect(or_p.default_effort == null);

    const gem_p = findServicePreset("gemini").?;
    try std.testing.expectEqualStrings("Google Gemini", gem_p.label);
    try std.testing.expectEqual(pmod.ProviderKind.openai_chat, gem_p.provider);
    try std.testing.expectEqual(core.harness.AuthMode.api_key, gem_p.default_auth);
    try std.testing.expectEqualStrings("GEMINI_API_KEY", gem_p.api_key_env);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/openai", gem_p.api_base);
    try std.testing.expectEqualStrings("gemini-4-neon", gem_p.default_model);
    try std.testing.expect(gem_p.default_effort == null);

    const google_p = findServicePreset("Google").?;
    try std.testing.expectEqualStrings("gemini", google_p.name);
    try std.testing.expectEqual(core.harness.AuthMode.api_key, google_p.default_auth);
    try std.testing.expectEqualStrings("GEMINI_API_KEY", google_p.api_key_env);
    try std.testing.expectEqualStrings("gemini-4-neon", google_p.default_model);
    try std.testing.expect(google_p.default_effort == null);

    const cer_p = findServicePreset("cerebras").?;
    try std.testing.expectEqualStrings("Cerebras", cer_p.label);
    try std.testing.expectEqual(pmod.ProviderKind.openai_chat, cer_p.provider);
    try std.testing.expectEqual(core.harness.AuthMode.api_key, cer_p.default_auth);
    try std.testing.expectEqualStrings("CEREBRAS_API_KEY", cer_p.api_key_env);
    try std.testing.expectEqualStrings("https://api.cerebras.ai/v1", cer_p.api_base);
    try std.testing.expectEqualStrings("qwen-3.8-27b", cer_p.default_model);
    try std.testing.expect(cer_p.default_effort == null);

    try std.testing.expect(findServicePreset("claude-subscription") == null);
    try std.testing.expect(findServicePreset("unknown") == null);

    try std.testing.expectEqual(prompt_mod.ShellMode.fast, parseShellModeFromConfigJson(gpa, "{}"));
    try std.testing.expectEqual(prompt_mod.ShellMode.login, parseShellModeFromConfigJson(gpa, "{\"shell_mode\":\"login\"}"));
    try std.testing.expectEqual(prompt_mod.ShellMode.persistent, parseShellModeFromConfigJson(gpa, "{\"shell_mode\":\"persistent\"}"));

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-store-ctx-{s}", .{&rh});
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }
    const home_dir = try std.fmt.allocPrint(gpa, "{s}/home", .{tmp_root});
    defer gpa.free(home_dir);
    const proj_dir = try std.fmt.allocPrint(gpa, "{s}/proj", .{tmp_root});
    defer gpa.free(proj_dir);
    try ensureDir(io, home_dir);
    try ensureDir(io, proj_dir);

    const cfg_path = try settingsPath(gpa, home_dir);
    defer gpa.free(cfg_path);
    try writeFileAtomicOpts(
        gpa,
        io,
        cfg_path,
        "{\"shell_mode\":\"login\",\"mcp_servers\":{" ++
            "\"zeta\":{\"command\":\"mcp-zeta\"}," ++
            "\"docs\":{\"url\":\"http://localhost:8080\"}," ++
            "\"alpha\":{\"url\":\"http://localhost:8081\"}," ++
            "\"empty_obj\":{}," ++
            "\"blank_url\":{\"url\":\"\"}," ++
            "\"blank_cmd\":{\"command\":\"\"}," ++
            "\"ignored\":\"not-an-obj\"" ++
            "}}\n",
        false,
        false,
    );

    const proj_agents = try std.fmt.allocPrint(gpa, "{s}/AGENTS.md", .{proj_dir});
    defer gpa.free(proj_agents);
    try writeFileAtomicOpts(gpa, io, proj_agents, "Project rule XYZ\n", false, false);

    const ctx1 = try buildContextBlockForSession(gpa, io, .{
        .home = home_dir,
        .cwd = proj_dir,
        .include_project = true,
    });
    defer gpa.free(ctx1);
    try std.testing.expect(std.mem.indexOf(u8, ctx1, "bash -lc") != null);
    const idx_alpha = std.mem.indexOf(u8, ctx1, "alpha") orelse return error.TestExpectedEqual;
    const idx_docs = std.mem.indexOf(u8, ctx1, "docs") orelse return error.TestExpectedEqual;
    const idx_zeta = std.mem.indexOf(u8, ctx1, "zeta") orelse return error.TestExpectedEqual;
    try std.testing.expect(idx_alpha < idx_docs and idx_docs < idx_zeta);
    try std.testing.expect(std.mem.indexOf(u8, ctx1, "empty_obj") == null);
    try std.testing.expect(std.mem.indexOf(u8, ctx1, "blank_url") == null);
    try std.testing.expect(std.mem.indexOf(u8, ctx1, "blank_cmd") == null);
    try std.testing.expect(std.mem.indexOf(u8, ctx1, "ignored") == null);
    try std.testing.expect(std.mem.indexOf(u8, ctx1, "Project rule XYZ") != null);

    const ctx2 = try buildContextBlockForSession(gpa, io, .{
        .home = home_dir,
        .cwd = proj_dir,
        .config_json = "{\"shell_mode\":\"persistent\"}\n",
        .include_project = false,
        .include_mcp_servers = false,
    });
    defer gpa.free(ctx2);
    try std.testing.expect(std.mem.indexOf(u8, ctx2, "<mcp_servers>") == null);
    try std.testing.expect(std.mem.indexOf(u8, ctx2, "docs") == null);
    try std.testing.expect(std.mem.indexOf(u8, ctx2, "persistent") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx2, "Project rule XYZ") == null);

    const ctx3 = try buildContextBlockForSession(gpa, io, .{
        .home = home_dir,
        .cwd = proj_dir,
        .shell_mode = .fast,
        .config_json = "{\"shell_mode\":\"login\"}\n",
        .include_project = false,
    });
    defer gpa.free(ctx3);
    try std.testing.expect(std.mem.indexOf(u8, ctx3, "bash --norc --noprofile -c") != null);
}

test "forkSession rejects symlinks and non-image files inside .state/blobs" {
    if (comptime !isPosixFs()) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const root = try std.fmt.allocPrint(gpa, "/tmp/hz-fork-symlink-{s}", .{&hex});
    defer {
        deleteTreeAuto(io, root);
        gpa.free(root);
    }
    const home = try std.fmt.allocPrint(gpa, "{s}/home", .{root});
    defer gpa.free(home);
    const work = try std.fmt.allocPrint(gpa, "{s}/work", .{root});
    defer gpa.free(work);
    const secret_path = try std.fmt.allocPrint(gpa, "{s}/secret.png", .{root});
    defer gpa.free(secret_path);
    try ensureDir(io, work);

    const png_bytes = [_]u8{
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xDE,
    };
    try writeFileAtomicOpts(gpa, io, secret_path, &png_bytes, false, false);

    const src_sdir = try createSessionDir(gpa, io, home, work, false, "{}");
    defer gpa.free(src_sdir);

    const src_blobs = try std.fmt.allocPrint(gpa, "{s}/.state/blobs", .{src_sdir});
    defer gpa.free(src_blobs);
    try ensurePrivateDir(io, src_blobs);

    const valid_blob = try std.fmt.allocPrint(gpa, "{s}/valid.png", .{src_blobs});
    defer gpa.free(valid_blob);
    try writeFileAtomicOpts(gpa, io, valid_blob, &png_bytes, true, false);

    const non_img_blob = try std.fmt.allocPrint(gpa, "{s}/notes.txt", .{src_blobs});
    defer gpa.free(non_img_blob);
    try writeFileAtomicOpts(gpa, io, non_img_blob, "not an image\n", true, false);

    const sym_blob = try std.fmt.allocPrint(gpa, "{s}/escape.png", .{src_blobs});
    defer gpa.free(sym_blob);
    try Io.Dir.cwd().symLink(io, secret_path, sym_blob, .{});

    const dst_sdir = try forkSession(gpa, io, home, src_sdir);
    defer gpa.free(dst_sdir);

    const dst_valid = try std.fmt.allocPrint(gpa, "{s}/.state/blobs/valid.png", .{dst_sdir});
    defer gpa.free(dst_valid);
    const dst_non_img = try std.fmt.allocPrint(gpa, "{s}/.state/blobs/notes.txt", .{dst_sdir});
    defer gpa.free(dst_non_img);
    const dst_sym = try std.fmt.allocPrint(gpa, "{s}/.state/blobs/escape.png", .{dst_sdir});
    defer gpa.free(dst_sym);

    try std.testing.expect(fileExists(io, dst_valid));
    try std.testing.expect(!fileExists(io, dst_non_img));
    try std.testing.expect(!fileExists(io, dst_sym));
}

test "forkSession propagates non-FileNotFound transcript errors, writeFileAtomicWithStat/readFileWithStatSig match, and loadImageBlob rejects intermediate/leaf symlinks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const root = try std.fmt.allocPrint(gpa, "/tmp/hz-store-p1-{s}", .{&hex});
    defer {
        deleteTreeAuto(io, root);
        gpa.free(root);
    }
    const home = try std.fmt.allocPrint(gpa, "{s}/home", .{root});
    defer gpa.free(home);
    const work = try std.fmt.allocPrint(gpa, "{s}/work", .{root});
    defer gpa.free(work);
    const outside = try std.fmt.allocPrint(gpa, "{s}/outside", .{root});
    defer gpa.free(outside);
    try ensureDir(io, work);
    try ensureDir(io, outside);

    const fpath = try std.fmt.allocPrint(gpa, "{s}/atomic.json", .{work});
    defer gpa.free(fpath);
    const wsig = (try writeFileAtomicWithStat(gpa, io, fpath, "{\"ok\":1}\n", false, true)).?;
    const rres = try readFileWithStatSig(gpa, io, fpath, 4096);
    defer gpa.free(rres.bytes);
    try std.testing.expectEqualStrings("{\"ok\":1}\n", rres.bytes);
    try std.testing.expect(rres.stat != null);
    try std.testing.expect(wsig.eql(rres.stat.?));

    const src_sdir = try createSessionDir(gpa, io, home, work, false, "{}");
    defer gpa.free(src_sdir);
    const bad_tr_dir = try std.fmt.allocPrint(gpa, "{s}/transcript.json", .{src_sdir});
    defer gpa.free(bad_tr_dir);
    try ensureDir(io, bad_tr_dir);
    try std.testing.expectError(error.IsDir, forkSession(gpa, io, home, src_sdir));

    if (comptime isPosixFs()) {
        const png_bytes = [_]u8{
            0x89, 'P',  'N',  'G',  0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 'I',  'H',  'D',  'R',
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
            0xDE,
        };
        const out_png = try std.fmt.allocPrint(gpa, "{s}/secret.png", .{outside});
        defer gpa.free(out_png);
        try writeFileAtomicOpts(gpa, io, out_png, &png_bytes, false, false);

        const real_sub = try std.fmt.allocPrint(gpa, "{s}/sub", .{work});
        defer gpa.free(real_sub);
        try ensureDir(io, real_sub);
        const inside_png = try std.fmt.allocPrint(gpa, "{s}/ok.png", .{real_sub});
        defer gpa.free(inside_png);
        try writeFileAtomicOpts(gpa, io, inside_png, &png_bytes, false, false);

        const dir_link = try std.fmt.allocPrint(gpa, "{s}/linked_dir", .{work});
        defer gpa.free(dir_link);
        try Io.Dir.symLinkAbsolute(io, outside, dir_link, .{});

        const in_link = try std.fmt.allocPrint(gpa, "{s}/alias.png", .{work});
        defer gpa.free(in_link);
        try Io.Dir.symLinkAbsolute(io, inside_png, in_link, .{});

        var ctx = ImageLoaderCtx{ .io = io, .workdir = work, .session_dir = src_sdir };
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();

        const res_ok = loadImageBlob(@ptrCast(&ctx), arena.allocator(), "sub/ok.png");
        try std.testing.expect(res_ok == .ok);

        const res_dir_sym = loadImageBlob(@ptrCast(&ctx), arena.allocator(), "linked_dir/secret.png");
        try std.testing.expect(res_dir_sym == .unavailable);
        try std.testing.expect(std.mem.indexOf(u8, res_dir_sym.unavailable, "outside workdir") != null);

        const res_leaf_sym = loadImageBlob(@ptrCast(&ctx), arena.allocator(), "alias.png");
        try std.testing.expect(res_leaf_sym == .unavailable);
        try std.testing.expect(std.mem.indexOf(u8, res_leaf_sym.unavailable, "outside workdir") != null);
    }
}

test "store readStreamingBounded enforces exact max_bytes limit and StreamTooLong" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tag = generateUuidHex32(io);
    const tmp = try std.fmt.allocPrint(gpa, "/tmp/hz-test-rsb-{s}", .{&tag});
    defer {
        deleteTreeAuto(io, tmp);
        gpa.free(tmp);
    }
    try ensureDir(io, tmp);

    const fpath = try std.fmt.allocPrint(gpa, "{s}/sample.txt", .{tmp});
    defer gpa.free(fpath);
    try writeFileAtomicOpts(gpa, io, fpath, "0123456789", false, false);

    {
        const f = try openFileAuto(io, fpath, .{ .mode = .read_only });
        defer f.close(io);
        const exact = try readStreamingBounded(gpa, io, f, 10);
        defer gpa.free(exact);
        try std.testing.expectEqualStrings("0123456789", exact);
    }
    {
        const f = try openFileAuto(io, fpath, .{ .mode = .read_only });
        defer f.close(io);
        try std.testing.expectError(error.StreamTooLong, readStreamingBounded(gpa, io, f, 9));
    }
    {
        const f = try openFileAuto(io, fpath, .{ .mode = .read_only });
        defer f.close(io);
        try std.testing.expectError(error.StreamTooLong, readStreamingBounded(gpa, io, f, 0));
    }

    const empty_path = try std.fmt.allocPrint(gpa, "{s}/empty.txt", .{tmp});
    defer gpa.free(empty_path);
    try writeFileAtomicOpts(gpa, io, empty_path, "", false, false);
    {
        const f = try openFileAuto(io, empty_path, .{ .mode = .read_only });
        defer f.close(io);
        const empty = try readStreamingBounded(gpa, io, f, 0);
        defer gpa.free(empty);
        try std.testing.expectEqualStrings("", empty);
    }
}

test "store SyncMode.full (F_FULLFSYNC), lazy ensureDir, and AppendHandle.sync" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tag = generateUuidHex32(io);
    const tmp = try std.fmt.allocPrint(gpa, "/tmp/hz-test-sync-{s}", .{&tag});
    defer {
        deleteTreeAuto(io, tmp);
        gpa.free(tmp);
    }

    // Write into a not-yet-existing nested directory to exercise lazy ensureDir on FileNotFound.
    const nested = try std.fmt.allocPrint(gpa, "{s}/deep/dir/secret.json", .{tmp});
    defer gpa.free(nested);
    const sig1 = (try writeFileAtomicWithStatSync(gpa, io, nested, "{\"a\":1}\n", true, .full)).?;
    try std.testing.expectEqual(@as(u64, 8), sig1.size);

    // Second write into existing directory takes the zero-ensureDir hot path.
    const sig2 = (try writeFileAtomicWithStatSync(gpa, io, nested, "{\"a\":2,\"b\":3}\n", true, .full)).?;
    try std.testing.expectEqual(@as(u64, 14), sig2.size);
    try std.testing.expect(!sig1.eql(sig2));

    const log_path = try std.fmt.allocPrint(gpa, "{s}/logs/journal.jsonl", .{tmp});
    defer gpa.free(log_path);
    var ah = try AppendHandle.open(io, log_path);
    defer ah.close(io);
    try ah.append(io, "{\"ok\":true}\n");
    try ah.sync(io);
}

test "store listSessions is OOM-safe under FailingAllocator" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tag = generateUuidHex32(io);
    const tmp = try std.fmt.allocPrint(gpa, "/tmp/hz-test-list-oom-{s}", .{&tag});
    defer {
        deleteTreeAuto(io, tmp);
        gpa.free(tmp);
    }
    const home = try std.fmt.allocPrint(gpa, "{s}/home", .{tmp});
    defer gpa.free(home);
    const work = try std.fmt.allocPrint(gpa, "{s}/work", .{tmp});
    defer gpa.free(work);
    try ensureDir(io, work);

    const s1 = try createSessionDir(gpa, io, home, work, true, "{\"provider\":\"anthropic\",\"model\":\"claude-opus-5-5\"}\n");
    defer gpa.free(s1);
    const m1 = try std.fmt.allocPrint(gpa, "{s}/.state/meta.json", .{s1});
    defer gpa.free(m1);
    try writeFileAtomicOpts(gpa, io, m1, "{\"turn\":3,\"model_calls\":4,\"input_tokens\":100,\"output_tokens\":50,\"cost_usd\":0.12,\"cost_known\":false}\n", false, false);

    const s2 = try createSessionDir(gpa, io, home, work, false, "{\"provider\":\"openai-responses\",\"model\":\"gpt-6.2-sol\"}\n");
    defer gpa.free(s2);
    const m2 = try std.fmt.allocPrint(gpa, "{s}/.state/meta.json", .{s2});
    defer gpa.free(m2);
    try writeFileAtomicOpts(gpa, io, m2, "{\"turn\":1,\"model_calls\":1,\"input_tokens\":10,\"output_tokens\":5,\"cost_usd\":0.01}\n", false, false);

    const s1_id = std.fs.path.basename(s1);
    const s2_id = std.fs.path.basename(s2);

    const Ctx = struct {
        io: Io,
        home: []const u8,
        work: []const u8,
        s1_id: []const u8,
        s2_id: []const u8,

        fn run(alloc: Allocator, ctx: @This()) !void {
            const list = try listSessions(alloc, ctx.io, ctx.home, ctx.work);
            defer {
                for (list) |*item| item.deinit(alloc);
                alloc.free(list);
            }
            try std.testing.expectEqual(@as(usize, 2), list.len);
            for ([_][]const u8{ ctx.s1_id, ctx.s2_id }) |id| {
                for (list) |item| {
                    if (std.mem.eql(u8, item.id, id)) break;
                } else return error.TestExpectedEqual;
            }
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, Ctx.run, .{Ctx{
        .io = io,
        .home = home,
        .work = work,
        .s1_id = s1_id,
        .s2_id = s2_id,
    }});
}

test "store listSessions reports only valid known costs, including zero" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tag = generateUuidHex32(io);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-test-list-cost-{s}", .{&tag});
    defer {
        deleteTreeAuto(io, home);
        gpa.free(home);
    }
    const dir = try createSessionDir(gpa, io, home, home, false, "{}");
    defer gpa.free(dir);
    const meta_path = try std.fmt.allocPrint(gpa, "{s}/.state/meta.json", .{dir});
    defer gpa.free(meta_path);

    const Case = struct { meta: ?[]const u8, cost: ?f64 = null };
    for ([_]Case{
        .{ .meta = null },
        .{ .meta = "{" },
        .{ .meta = "{}" },
        .{ .meta = "{\"cost_known\":true}" },
        .{ .meta = "{\"cost_usd\":null}" },
        .{ .meta = "{\"cost_usd\":null,\"cost_known\":true}" },
        .{ .meta = "{\"cost_usd\":-1,\"cost_known\":true}" },
        .{ .meta = "{\"cost_usd\":1e999}" },
        .{ .meta = "{\"cost_usd\":\"1.25\"}" },
        .{ .meta = "{\"cost_usd\":0.12,\"cost_known\":false}" },
        .{ .meta = "{\"cost_usd\":0.12,\"cost_known\":true}", .cost = 0.12 },
        .{ .meta = "{\"cost_usd\":0.01}", .cost = 0.01 },
        .{ .meta = "{\"cost_usd\":0}", .cost = 0 },
    }) |case| {
        if (case.meta) |meta| try writeFileAtomicOpts(gpa, io, meta_path, meta, false, false);
        const list = try listSessions(gpa, io, home, home);
        defer {
            for (list) |*item| item.deinit(gpa);
            gpa.free(list);
        }
        try std.testing.expectEqual(@as(usize, 1), list.len);
        try std.testing.expectEqualStrings(std.fs.path.basename(dir), list[0].id);
        try std.testing.expectEqual(case.cost, list[0].cost_usd);
    }
}

test "forkSession locks source, copies/rewrites log/outputs into fork, mints fresh session_id, and survives parent deletion" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tag = generateUuidHex32(io);
    const tmp = try std.fmt.allocPrint(gpa, "/tmp/hz-test-fork-out-{s}", .{&tag});
    defer {
        deleteTreeAuto(io, tmp);
        gpa.free(tmp);
    }
    const home = try std.fmt.allocPrint(gpa, "{s}/home", .{tmp});
    defer gpa.free(home);
    const work = try std.fmt.allocPrint(gpa, "{s}/work", .{tmp});
    defer gpa.free(work);
    try ensureDir(io, work);

    const src_sdir = try createSessionDir(gpa, io, home, work, false, "{\"provider\":\"openai-responses\",\"model\":\"gpt-6.2-sol\"}\n");
    defer gpa.free(src_sdir);

    const src_out_file = try std.fmt.allocPrint(gpa, "{s}/log/outputs/t001_c1.txt", .{src_sdir});
    defer gpa.free(src_out_file);
    try writeFileAtomicOpts(gpa, io, src_out_file, "$ echo hello\nhello from parent output\n", false, false);

    const src_journal = try std.fmt.allocPrint(gpa, "{s}/log/journal.jsonl", .{src_sdir});
    defer gpa.free(src_journal);
    const journal_line = try std.fmt.allocPrint(
        gpa,
        "{{\"kind\":\"tool_result\",\"turn\":1,\"output\":\"{s}\",\"exit_code\":0}}\n",
        .{src_out_file},
    );
    defer gpa.free(journal_line);
    try writeFileAtomicOpts(gpa, io, src_journal, journal_line, false, false);

    const src_tx = try std.fmt.allocPrint(gpa, "{s}/transcript.json", .{src_sdir});
    defer gpa.free(src_tx);
    const tx_body = try std.fmt.allocPrint(
        gpa,
        "[{{\"type\":\"function_call_output\",\"output\":\"...full output: {s}]...\"}}\n]",
        .{src_out_file},
    );
    defer gpa.free(tx_body);
    try writeFileAtomicOpts(gpa, io, src_tx, tx_body, false, false);

    const orig_tx_sha = json_util.sha256Hex(tx_body);
    const orig_sid = "11111111222243338444555555555555";
    const src_meta = try std.fmt.allocPrint(gpa, "{s}/.state/meta.json", .{src_sdir});
    defer gpa.free(src_meta);
    const meta_body = try std.fmt.allocPrint(
        gpa,
        "{{\"turn\":2,\"session_id\":\"{s}\",\"transcript_sha\":\"{s}\"}}\n",
        .{ orig_sid, &orig_tx_sha },
    );
    defer gpa.free(meta_body);
    try writeFileAtomicOpts(gpa, io, src_meta, meta_body, false, false);

    // Holding SessionLock on source must block forkSession with error.SessionBusy and removeSession with error.SessionActive.
    {
        var lk = try SessionLock.acquire(gpa, io, src_sdir);
        defer lk.release();
        try std.testing.expectError(error.SessionBusy, forkSession(gpa, io, home, src_sdir));
        try std.testing.expectError(error.SessionActive, removeSession(gpa, io, src_sdir));
    }

    const fork_sdir = try forkSession(gpa, io, home, src_sdir);
    defer gpa.free(fork_sdir);

    // Delete parent session completely!
    try removeSession(gpa, io, src_sdir);
    try std.testing.expect(!fileExists(io, src_out_file));

    // Verify fork has a fresh distinct session_id in `.state/meta.json`.
    const fork_meta_path = try std.fmt.allocPrint(gpa, "{s}/.state/meta.json", .{fork_sdir});
    defer gpa.free(fork_meta_path);
    const fork_meta_raw = try readFileAllocAuto(gpa, io, fork_meta_path, 64 * 1024);
    defer gpa.free(fork_meta_raw);
    var mp = try json_util.parse(gpa, fork_meta_raw);
    defer mp.deinit();
    const fork_sid = json_util.getString(mp.value, "session_id") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 32), fork_sid.len);
    try std.testing.expect(!std.mem.eql(u8, orig_sid, fork_sid));
    try std.testing.expectEqual(@as(?i64, 2), json_util.getInt(mp.value, "turn"));

    // Verify fork's journal.jsonl and transcript.json point to the fork's copied log/outputs/ file, which is readable.
    const fork_out_file = try std.fmt.allocPrint(gpa, "{s}/log/outputs/t001_c1.txt", .{fork_sdir});
    defer gpa.free(fork_out_file);
    const fork_out_raw = try readFileAllocAuto(gpa, io, fork_out_file, 64 * 1024);
    defer gpa.free(fork_out_raw);
    try std.testing.expectEqualStrings("$ echo hello\nhello from parent output\n", fork_out_raw);

    const fork_journal_path = try std.fmt.allocPrint(gpa, "{s}/log/journal.jsonl", .{fork_sdir});
    defer gpa.free(fork_journal_path);
    const fork_journal_raw = try readFileAllocAuto(gpa, io, fork_journal_path, 64 * 1024);
    defer gpa.free(fork_journal_raw);
    var jp = try json_util.parse(gpa, std.mem.trimEnd(u8, fork_journal_raw, "\r\n"));
    defer jp.deinit();
    try std.testing.expectEqualStrings(fork_out_file, json_util.getString(jp.value, "output").?);

    const fork_tx_path = try std.fmt.allocPrint(gpa, "{s}/transcript.json", .{fork_sdir});
    defer gpa.free(fork_tx_path);
    const fork_tx_raw = try readFileAllocAuto(gpa, io, fork_tx_path, 64 * 1024);
    defer gpa.free(fork_tx_raw);
    try std.testing.expect(std.mem.indexOf(u8, fork_tx_raw, fork_out_file) != null);
    try std.testing.expect(std.mem.indexOf(u8, fork_tx_raw, src_out_file) == null);
    const expected_fork_sha = json_util.sha256Hex(fork_tx_raw);
    try std.testing.expectEqualStrings(&expected_fork_sha, json_util.getString(mp.value, "transcript_sha").?);

    // Verify removeSession propagates deleteTree errors (e.g. read-only parent dir) instead of swallowing them.
    if (comptime isPosixFs()) {
        const is_root = comptime_root: {
            if (builtin.link_libc) break :comptime_root std.c.geteuid() == 0;
            break :comptime_root false;
        };
        if (!is_root) {
            const locked_parent = try std.fmt.allocPrint(gpa, "{s}/ro_parent", .{tmp});
            defer {
                Io.Dir.cwd().setFilePermissions(io, locked_parent, Io.File.Permissions.fromMode(0o700), .{}) catch {};
                gpa.free(locked_parent);
            }
            const ro_sess = try std.fmt.allocPrint(gpa, "{s}/sess_ro", .{locked_parent});
            defer gpa.free(ro_sess);
            const ro_state = try std.fmt.allocPrint(gpa, "{s}/.state", .{ro_sess});
            defer gpa.free(ro_state);
            try ensureDir(io, ro_state);
            const ro_lock_seed = try std.fmt.allocPrint(gpa, "{s}/session.lock", .{ro_state});
            defer gpa.free(ro_lock_seed);
            try writeFileAtomicOpts(gpa, io, ro_lock_seed, "", false, false);

            // Lock parent directory read-only so `deleteTree` fails with AccessDenied when unlinking `sess_ro`.
            try Io.Dir.cwd().setFilePermissions(io, locked_parent, Io.File.Permissions.fromMode(0o500), .{});
            try std.testing.expectError(error.AccessDenied, removeSession(gpa, io, ro_sess));
            try Io.Dir.cwd().setFilePermissions(io, locked_parent, Io.File.Permissions.fromMode(0o700), .{});
            try removeSession(gpa, io, ro_sess);
        }
    }
}

test "drainPendingAttachments recovers orphaned drain files and preserves queue on OOM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tag = generateUuidHex32(io);
    const tmp = try std.fmt.allocPrint(gpa, "/tmp/hz-test-orphan-drain-{s}", .{&tag});
    defer {
        deleteTreeAuto(io, tmp);
        gpa.free(tmp);
    }
    const sess_dir = try std.fmt.allocPrint(gpa, "{s}/sess", .{tmp});
    defer gpa.free(sess_dir);
    const work_dir = try std.fmt.allocPrint(gpa, "{s}/work", .{tmp});
    defer gpa.free(work_dir);
    try ensureDir(io, sess_dir);
    try ensureDir(io, work_dir);

    const png_bytes = [_]u8{
        0x89, 'P',  'N',  'G',  0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x04,
        0x08, 0x02, 0x00, 0x00, 0x00,
    };
    const img_path = try std.fmt.allocPrint(gpa, "{s}/a.png", .{work_dir});
    defer gpa.free(img_path);
    try writeFileAtomicOpts(gpa, io, img_path, &png_bytes, false, false);

    var blob = try storeAttachmentBlob(gpa, io, sess_dir, "a.png", work_dir, DEFAULT_MAX_ATTACHMENT_BYTES);
    defer blob.deinit(gpa);

    // 1. Simulate a prior crash that left an orphaned `attachments.drain.<id>.jsonl` with NO `attachments.jsonl`.
    //    Leading `-` (0x2D) always sorts before hex digits (`0`..`f`) so crash-replay order is 100% deterministic.
    const orphan_path = try std.fmt.allocPrint(gpa, "{s}/.state/attachments.drain.-orphan.jsonl", .{sess_dir});
    defer gpa.free(orphan_path);
    const orphan_line = try std.fmt.allocPrint(
        gpa,
        "{{\"blob_path\":\"{s}\",\"orig_path\":\"orphan.png\",\"media_type\":\"image/png\"}}\n",
        .{blob.blob_path},
    );
    defer gpa.free(orphan_line);
    try writeFileAtomicOpts(gpa, io, orphan_path, orphan_line, false, false);

    // Also enqueue a fresh attachment in `attachments.jsonl` to confirm FIFO order (orphan first, fresh second).
    try enqueueAttachment(gpa, io, sess_dir, blob.blob_path, "fresh.png", "image/png");

    // Simulate OOM partway through `drainPendingAttachments`: must return OutOfMemory and NOT lose attachments.
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 6 });
    try std.testing.expectError(error.OutOfMemory, drainPendingAttachments(failing.allocator(), io, sess_dir));

    // 2. First drain recovers BOTH orphan + fresh, leaving `.drain.*.jsonl` files intact on disk
    //    until explicitly committed via `deleteDrainFiles`. Simulate a crash before persist by
    //    calling `deinit` without committing.
    {
        var crashed = try drainPendingAttachments(gpa, io, sess_dir);
        defer crashed.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 2), crashed.items.len);
        try std.testing.expectEqualStrings("orphan.png", crashed.items[0].orig_path);
        try std.testing.expectEqualStrings("fresh.png", crashed.items[1].orig_path);
        try std.testing.expectEqual(@as(usize, 2), crashed.drain_files.len);
        for (crashed.drain_files) |dp| {
            try std.testing.expect(fileExists(io, dp));
        }

        // Excluding already-tracked drain files returns 0 items (prevents duplicate delivery across tools).
        var dup_check = try drainPendingAttachmentsExcluding(gpa, io, sess_dir, crashed.drain_files);
        defer dup_check.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), dup_check.items.len);
        try std.testing.expectEqual(@as(usize, 0), dup_check.drain_files.len);
    }

    // 3. After simulated crash (deinit without commit), the next startup drain MUST recover BOTH
    //    entries again, and committing via `deleteDrainFiles` removes all `.drain.*.jsonl` files.
    var recovered = try drainPendingAttachments(gpa, io, sess_dir);
    defer recovered.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), recovered.items.len);
    try std.testing.expectEqualStrings("orphan.png", recovered.items[0].orig_path);
    try std.testing.expectEqualStrings("fresh.png", recovered.items[1].orig_path);
    try std.testing.expectEqual(@as(usize, 2), recovered.drain_files.len);
    try std.testing.expect(fileExists(io, orphan_path));

    deleteDrainFiles(gpa, io, recovered.drain_files);
    gpa.free(recovered.drain_files);
    recovered.drain_files = &.{};
    try std.testing.expect(!fileExists(io, orphan_path));

    // 4. Once committed via `deleteDrainFiles`, subsequent drains must return 0 items.
    var empty = try drainPendingAttachments(gpa, io, sess_dir);
    defer empty.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);
    try std.testing.expectEqual(@as(usize, 0), empty.drain_files.len);
}
