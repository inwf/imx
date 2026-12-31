const std = @import("std");
const sys = @import("sys.zig");
const config = @import("config.zig");
const c = sys.c;

pub const variable = "IMX_SESSION_ID";

pub fn isFile(name: []const u8) bool {
    if (name.len != 46 or !std.mem.startsWith(u8, name, "identity-")) return false;
    if (!std.mem.endsWith(u8, name, ".name") and !std.mem.endsWith(u8, name, ".next")) return false;
    for (name[9..41]) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

pub const Identity = struct {
    id: [32]u8,
    filename: [47:0]u8,
    pending: [47:0]u8,
    live_fd: c_int,
    pending_fd: ?c_int = null,

    pub fn create(io: std.Io, directory: c_int, name: []const u8) !Identity {
        var random: [16]u8 = undefined;
        io.random(&random);
        var self: Identity = undefined;
        self.id = std.fmt.bytesToHex(random, .lower);
        _ = try std.fmt.bufPrintSentinel(&self.filename, "identity-{s}.name", .{self.id}, 0);
        _ = try std.fmt.bufPrintSentinel(&self.pending, "identity-{s}.next", .{self.id}, 0);
        self.live_fd = try sys.check(c.openat(directory, &self.filename, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600)), "open(session identity)");
        self.pending_fd = null;
        errdefer self.remove(directory);
        try writeName(self.live_fd, name);
        return self;
    }

    pub fn prepare(self: *Identity, directory: c_int, name: []const u8) !void {
        self.pending_fd = try sys.check(c.openat(directory, &self.pending, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600)), "open(session name update)");
        errdefer self.cancel(directory);
        try writeName(self.pending_fd.?, name);
    }

    pub fn commit(self: *Identity, directory: c_int) !void {
        _ = try sys.check(c.renameat(directory, &self.pending, directory, &self.filename), "rename(session identity)");
        sys.close(self.live_fd);
        self.live_fd = self.pending_fd.?;
        self.pending_fd = null;
    }

    pub fn cancel(self: *Identity, directory: c_int) void {
        sys.close(self.pending_fd orelse return);
        self.pending_fd = null;
        if (c.unlinkat(directory, &self.pending, 0) < 0 and c.__errno_location().* != c.ENOENT) @panic("failed to remove pending session name");
    }

    pub fn remove(self: *const Identity, directory: c_int) void {
        sys.close(self.live_fd);
        if (c.unlinkat(directory, &self.filename, 0) < 0 and c.__errno_location().* != c.ENOENT) @panic("failed to remove session identity");
    }
};

fn writeName(fd: c_int, name: []const u8) !void {
    try sys.writeAll(fd, name, false);
    try sys.writeAll(fd, "\n", false);
    // 后台被强行终止后，名称文件可能残留。锁随后台退出自动释放，避免同名新会话被统计为在线。
    var record: c.struct_flock = .{ .l_type = c.F_WRLCK, .l_whence = c.SEEK_SET, .l_start = 0, .l_len = 1, .l_pid = 0 };
    _ = try sys.check(c.fcntl(fd, c.F_OFD_SETLK, &record), "fcntl(identity lifetime)");
}

pub fn current(allocator: std.mem.Allocator) !?[]const u8 {
    const id = config.env(variable) orelse return config.env("IMX_SESSION");
    return try resolve(allocator, id);
}

pub fn resolve(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    return lookup(allocator, id, false);
}

pub fn resolveLive(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    return lookup(allocator, id, true);
}

fn lookup(allocator: std.mem.Allocator, id: []const u8, live: bool) ![]u8 {
    if (id.len != 32) return error.InvalidSessionIdentity;
    for (id) |byte| if (!std.ascii.isHex(byte)) return error.InvalidSessionIdentity;
    const runtime = try config.runtimePath(allocator);
    defer allocator.free(runtime);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/identity-{s}.name", .{ runtime, id }, 0);
    defer allocator.free(path);
    const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_NONBLOCK);
    if (fd < 0) {
        if (c.__errno_location().* == c.ENOENT) return error.SessionNotFound;
        return sys.failure("open(session identity)");
    }
    defer sys.close(fd);
    const stat = try sys.stat(fd);
    if (stat.uid != c.getuid() or stat.mode & 0o077 != 0 or stat.mode & c.S_IFMT != c.S_IFREG or stat.size < 2 or stat.size > 65) return error.InvalidSessionIdentity;
    if (live) {
        var record: c.struct_flock = .{ .l_type = c.F_RDLCK, .l_whence = c.SEEK_SET, .l_start = 0, .l_len = 1, .l_pid = 0 };
        _ = try sys.check(c.fcntl(fd, c.F_OFD_GETLK, &record), "fcntl(query identity lifetime)");
        if (record.l_type != c.F_WRLCK or record.l_pid != -1) return error.SessionNotFound;
    }
    var buffer: [65]u8 = undefined;
    const name = buffer[0..@intCast(stat.size)];
    try sys.readExact(fd, name);
    if (name[name.len - 1] != '\n') return error.InvalidSessionIdentity;
    try config.validateName(name[0 .. name.len - 1]);
    return try allocator.dupe(u8, name[0 .. name.len - 1]);
}

pub const Live = struct {
    id: [32]u8,
    name: []const u8,

    fn less(_: void, left: Live, right: Live) bool {
        return std.mem.lessThan(u8, left.name, right.name);
    }
};

// 选择器持有打开时的身份。即便预览期间发生重命名，确认时仍然指向同一会话。
pub fn listLive(arena: std.mem.Allocator, io: std.Io, root: *const config.Config) ![]const Live {
    var result: std.ArrayList(Live) = .empty;
    const dir = try (std.Io.Dir{ .handle = root.dir_fd }).openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (!isFile(entry.name) or !std.mem.endsWith(u8, entry.name, ".name")) continue;
        const id = entry.name[9..41].*;
        const name = resolveLive(arena, &id) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        try result.append(arena, .{ .id = id, .name = name });
    }
    std.mem.sort(Live, result.items, {}, Live.less);
    return result.toOwnedSlice(arena);
}
