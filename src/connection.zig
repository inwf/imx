const std = @import("std");
const config = @import("config.zig");
const server = @import("server.zig");
const sys = @import("sys.zig");
const c = sys.c;

pub fn openExistingNonblocking(io: std.Io, root: *const config.Config, name: []const u8) !c_int {
    if (try root.connectNonblocking()) |legacy| return legacy;
    var endpoint = (try root.session(io, name, false)) orelse return error.SessionNotFound;
    defer endpoint.deinit();
    return (try endpoint.connectNonblocking()) orelse error.SessionNotFound;
}

pub fn open(allocator: std.mem.Allocator, io: std.Io, root: *const config.Config, name: []const u8, create: bool) !c_int {
    if (try root.connect()) |legacy| return legacy;
    var endpoint = (try root.session(io, name, create)) orelse return error.SessionNotFound;
    defer endpoint.deinit();
    try endpoint.lock();
    defer endpoint.unlock() catch @panic("failed to release startup lock");
    if (try endpoint.connect()) |fd| return fd;
    if (!create) return error.SessionNotFound;
    try server.start(allocator, io, &endpoint);
    return (try endpoint.connect()) orelse error.DaemonStartFailed;
}

// 创建工作区窗格时不与已有会话共享名称。启动锁覆盖从检查空位到新后台完成监听的整个过程。
pub fn newShell(allocator: std.mem.Allocator, io: std.Io, root: *const config.Config, name_buffer: []u8) !struct { fd: c_int, name: []const u8 } {
    if (try root.connect()) |legacy| {
        sys.close(legacy);
        return error.WorkspaceUnsupportedByBackend;
    }
    var index: usize = 1;
    while (true) : (index += 1) {
        const name = try std.fmt.bufPrint(name_buffer, "shell-{d}", .{index});
        var endpoint = (try root.session(io, name, true)).?;
        defer endpoint.deinit();
        if (c.flock(endpoint.lock_fd, c.LOCK_EX | c.LOCK_NB) < 0) {
            if (c.__errno_location().* == c.EAGAIN or c.__errno_location().* == c.EINTR) continue;
            return sys.failure("flock(new shell)");
        }
        if (try endpoint.hasLiveSession()) continue;
        if (try endpoint.connectNonblocking()) |other| {
            sys.close(other);
            continue;
        }
        try server.start(allocator, io, &endpoint);
        return .{ .fd = (try endpoint.connect()) orelse return error.DaemonStartFailed, .name = name };
    }
}
