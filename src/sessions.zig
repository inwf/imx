const std = @import("std");
const sys = @import("sys.zig");
const c = sys.c;
const config = @import("config.zig");
const protocol = @import("protocol.zig");
const terminal = @import("terminal.zig");

pub const Query = struct {
    name: []const u8,
    fd: c_int = -1,
    state: enum { pending, running, missing, unresponsive, failed } = .pending,
    failure: []const u8 = "InvalidResponse",
    reader: protocol.Reader = .{},
    output: protocol.Queue = .{},
    snapshot: std.ArrayList(u8) = .empty,
    acknowledged: bool = false,
    info: ?protocol.SessionInfo = null,
    parsed: ?std.json.Parsed(protocol.SessionInfo) = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, root: *const config.Config, name: []const u8, request: []const u8, names_only: bool) !Query {
        var endpoint = (try root.session(io, name, false)) orelse return error.SessionNotFound;
        defer endpoint.deinit();
        if (names_only and try endpoint.hasLiveSession()) return .{ .name = name, .state = .running };
        const fd = (endpoint.connectNonblocking() catch |err| switch (err) {
            error.BackendTimeout => return .{ .name = name, .state = .unresponsive },
            else => return err,
        }) orelse return error.SessionNotFound;
        return connected(allocator, name, fd, request);
    }

    pub fn connected(allocator: std.mem.Allocator, name: []const u8, fd: c_int, request: []const u8) !Query {
        var query: Query = .{ .name = name, .fd = fd };
        errdefer query.deinit(allocator);
        try query.output.message(allocator, .info, request);
        return query;
    }

    pub fn deinit(self: *Query, allocator: std.mem.Allocator) void {
        if (self.fd >= 0) sys.close(self.fd);
        if (self.parsed) |parsed| parsed.deinit();
        self.reader.deinit(allocator);
        self.output.deinit(allocator);
        self.snapshot.deinit(allocator);
    }

    pub fn pollEvent(self: *const Query) c.struct_pollfd {
        if (self.state != .pending) return sys.inactive;
        return sys.pollFd(self.fd, true, self.output.pending().len > 0);
    }

    pub fn update(self: *Query, allocator: std.mem.Allocator, events: c_short) !void {
        if (self.state != .pending) return;
        self.exchange(allocator, events) catch |err| {
            if (err == error.OutOfMemory) return err;
            self.state = .failed;
            self.failure = @errorName(err);
        };
    }

    fn exchange(self: *Query, allocator: std.mem.Allocator, events: c_short) !void {
        if (events & c.POLLOUT != 0) try self.output.flush(self.fd, true);
        if (events & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) try self.read(allocator);
    }

    fn finish(self: *Query, allocator: std.mem.Allocator) !void {
        if (!self.acknowledged) return error.ConnectionClosed;
        if (!self.reader.empty()) return error.InvalidResponse;
        self.parsed = try std.json.parseFromSlice(protocol.SessionInfo, allocator, self.snapshot.items, .{ .allocate = .alloc_always });
        const info = self.parsed.?.value;
        try config.validateName(info.name);
        if (info.pid <= 0) return error.InvalidResponse;
        if (!std.mem.eql(u8, info.name, self.name)) {
            self.state = .missing;
            return;
        }
        self.info = info;
        self.state = .running;
    }

    fn read(self: *Query, allocator: std.mem.Allocator) !void {
        if (!try self.reader.receive(allocator, self.fd)) return self.finish(allocator);
        while (try self.reader.next()) |message| {
            switch (message.tag) {
                .ok => {
                    if (self.acknowledged or message.payload.len != 0) return error.InvalidMessage;
                    self.acknowledged = true;
                },
                .output => {
                    if (!self.acknowledged or self.snapshot.items.len + message.payload.len > protocol.max_payload) return error.InvalidMessage;
                    try self.snapshot.appendSlice(allocator, message.payload);
                },
                .failure => {
                    if (std.mem.eql(u8, message.payload, "SessionNotFound")) {
                        self.state = .missing;
                    } else {
                        self.state = .failed;
                        self.failure = message.payload;
                    }
                    return;
                },
                else => return error.InvalidMessage,
            }
        }
    }
};

pub fn names(allocator: std.mem.Allocator, io: std.Io, root: *const config.Config, suffix: []const u8) ![][]const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (result.items) |name| allocator.free(name);
        result.deinit(allocator);
    }
    const directory = try (std.Io.Dir{ .handle = root.dir_fd }).openDir(io, ".", .{ .iterate = true });
    defer directory.close(io);
    var iterator = directory.iterate();
    while (try iterator.next(io)) |entry| {
        const name = config.fileSession(entry.name, suffix) orelse continue;
        const copy = try allocator.dupe(u8, name);
        errdefer allocator.free(copy);
        try result.append(allocator, copy);
    }
    std.mem.sort([]const u8, result.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return result.toOwnedSlice(allocator);
}

pub fn list(allocator: std.mem.Allocator, io: std.Io, root: *const config.Config, created_format: [:0]const u8, prefix: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const available = try names(memory, io, root, ".sock");
    var queries: std.ArrayList(Query) = .empty;
    defer for (queries.items) |*query| query.deinit(memory);
    const request = try std.json.Stringify.valueAlloc(memory, protocol.ListOptions{ .created_format = created_format, .names_only = prefix != null }, .{});
    const deadline: sys.Deadline = .{ .at = try sys.monotonicMilliseconds() + @as(i64, if (prefix != null) 250 else 1000) };
    for (available) |name| {
        if (prefix) |value| if (!std.mem.startsWith(u8, name, value)) continue;
        var query = Query.init(memory, io, root, name, request, prefix != null) catch |err| switch (err) {
            error.SessionNotFound => continue,
            else => return err,
        };
        queries.append(memory, query) catch |err| {
            query.deinit(memory);
            return err;
        };
    }
    const pollfds = try memory.alloc(c.struct_pollfd, queries.items.len);
    while (true) {
        var pending: usize = 0;
        for (queries.items, pollfds) |query, *event| {
            pending += @intFromBool(query.state == .pending);
            event.* = query.pollEvent();
        }
        if (pending == 0) break;
        if (deadline.timeout(try sys.monotonicMilliseconds()) == 0) break;
        if (!try deadline.poll(pollfds, "poll(session queries)")) break;
        for (queries.items, pollfds) |*query, event| {
            try query.update(memory, event.revents);
        }
    }
    for (queries.items) |*query| if (query.state == .pending) {
        query.state = .unresponsive;
    };
    if (prefix != null) {
        for (queries.items) |query| {
            if (query.state == .running or query.state == .unresponsive) {
                try sys.writeAll(1, query.name, false);
                try sys.writeAll(1, "\n", false);
            } else if (query.state == .failed) {
                std.log.err("session {s}: {s}", .{ query.name, query.failure });
            }
        }
        return;
    }
    var rows: std.ArrayList([6][]const u8) = .empty;
    for (queries.items) |query| {
        if (query.state == .missing) continue;
        if (query.info) |info| {
            try rows.append(memory, .{ info.name, try std.fmt.allocPrint(memory, "{d}", .{info.pid}), try std.fmt.allocPrint(memory, "{d}", .{info.clients}), info.created, "running", info.directory });
        } else {
            const status = if (query.state == .unresponsive) "unresponsive" else try std.fmt.allocPrint(memory, "error:{s}", .{query.failure});
            try rows.append(memory, .{ query.name, "-", "-", "-", status, "-" });
        }
    }
    if (rows.items.len == 0) return sys.writeAll(1, "No sessions.\n", false);
    const headings = [6][]const u8{ "NAME", "PID", "CLIENTS", "CREATED", "STATUS", "DIRECTORY" };
    var widths = [_]usize{ 4, 3, 7, 7, 6, 9 };
    const table = c.isatty(1) != 0;
    if (table) for (rows.items) |row| {
        for (row, &widths) |field, *width| width.* = @max(width.*, try displayWidth(field));
    };
    var output = std.Io.Writer.Allocating.init(memory);
    try writeRow(&output.writer, &headings, &widths, table);
    for (rows.items) |row| try writeRow(&output.writer, &row, &widths, table);
    try sys.writeAll(1, output.written(), false);
}

pub fn displayWidth(value: []const u8) !usize {
    var iterator = (try std.unicode.Utf8View.init(value)).iterator();
    var width: usize = 0;
    while (iterator.nextCodepoint()) |point| width += terminal.vt.unicode.codepointWidth(point);
    return width;
}

pub fn writeRow(writer: *std.Io.Writer, fields: []const []const u8, widths: []const usize, table: bool) !void {
    for (fields, widths, 0..) |field, width, index| {
        try writer.writeAll(field);
        if (index == fields.len - 1) {
            try writer.writeByte('\n');
        } else if (table) {
            try writer.splatByteAll(' ', width - try displayWidth(field) + 2);
        } else try writer.writeByte('\t');
    }
}
