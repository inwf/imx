const std = @import("std");
const sys = @import("sys.zig");
const config = @import("config.zig");
const protocol = @import("protocol.zig");
const c = sys.c;
const Query = @import("sessions.zig").Query;
const context = @import("pane_context.zig");

fn connect(allocator: std.mem.Allocator, io: std.Io, state: context.State) !c_int {
    var root = try config.Config.initPath(allocator, io, state.directory);
    defer root.deinit();
    return @import("connection.zig").openExistingNonblocking(io, &root, state.session);
}

pub const DirectoryRequest = struct {
    query: Query,
    deadline: i64,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, state: context.State) !DirectoryRequest {
        const deadline = try sys.monotonicMilliseconds() + 2000;
        const name = try allocator.dupe(u8, state.session);
        errdefer allocator.free(name);
        const fd = try connect(allocator, io, state);
        return .{ .query = try Query.connected(allocator, name, fd, "{}"), .deadline = deadline };
    }

    pub fn deinit(self: *DirectoryRequest, allocator: std.mem.Allocator) void {
        allocator.free(self.query.name);
        self.query.deinit(allocator);
    }

    pub fn poll(self: *DirectoryRequest, allocator: std.mem.Allocator, io: std.Io, events: c_short, now: i64) !?[]u8 {
        if (now >= self.deadline) return error.SessionDirectoryTimeout;
        try self.query.update(allocator, events);
        if (self.query.state == .pending) return null;
        const info = self.query.info orelse return error.SessionDirectoryUnavailable;
        // 列表中的目录经过转义，分屏必须继承原始路径字节。
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        return try allocator.dupe(u8, try sys.processDirectory(io, info.pid, &buffer));
    }
};

pub const CloseRequest = struct {
    fd: c_int,
    input: protocol.Queue = .{},
    reader: protocol.Reader = .{},
    deadline: ?i64 = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, state: context.State) !?CloseRequest {
        std.debug.assert(!state.read_only);
        const fd = connect(allocator, io, state) catch |err| switch (err) {
            error.SessionNotFound => return null,
            else => return err,
        };
        var request: CloseRequest = .{ .fd = fd };
        errdefer request.deinit(allocator);
        if (state.session_id) |id| {
            const payload = try std.json.Stringify.valueAlloc(allocator, protocol.SessionTarget{ .name = state.session, .expected_id = id }, .{});
            defer allocator.free(payload);
            try request.input.message(allocator, .kill_current, payload);
        } else try request.input.message(allocator, .kill, state.session);
        return request;
    }

    pub fn start(self: *CloseRequest) !void {
        // 确认前不计时，后台终止会话进程最多需要五秒。
        self.deadline = try sys.monotonicMilliseconds() + 6000;
    }

    pub fn poll(self: *CloseRequest, allocator: std.mem.Allocator, events: c_short, now: i64) !bool {
        if (now >= self.deadline.?) return error.SessionCloseTimeout;
        if (events & c.POLLOUT != 0) try self.input.flush(self.fd, true);
        if (events & (c.POLLIN | c.POLLHUP | c.POLLERR) == 0) return false;
        const alive = try self.reader.receive(allocator, self.fd);
        if (try self.reader.next()) |reply| {
            switch (reply.tag) {
                .ok => if (reply.payload.len != 0) return error.InvalidMessage,
                .failure => if (!std.mem.eql(u8, reply.payload, "SessionNotFound")) return error.SessionCloseFailed,
                else => return error.InvalidMessage,
            }
            return true;
        }
        if (!alive) return error.ConnectionClosed;
        return false;
    }

    pub fn deinit(self: *CloseRequest, allocator: std.mem.Allocator) void {
        sys.close(self.fd);
        self.input.deinit(allocator);
        self.reader.deinit(allocator);
    }
};
