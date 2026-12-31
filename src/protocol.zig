const std = @import("std");
const sys = @import("sys.zig");

pub const max_payload = 128 * 1024;
pub const max_queue = 256 * 1024;
pub const snapshot_chunk = 16 * 1024;
pub const max_output = 16 * 1024 * 1024;
const bytes_per_cell = 128;

comptime {
    if (snapshot_chunk > max_payload) @compileError("Snapshot chunk exceeds the message limit");
    if (sys.Size.max_cols * sys.Size.max_rows * bytes_per_cell > max_output)
        @compileError("A full screen exceeds the output budget");
}

pub const Tag = enum(u16) { attach = 1, list = 2, cat = 3, detach = 4, kill = 5, input = 6, resize = 7, output = 8, ok = 9, failure = 10, done = 11, info = 12, switch_prepare = 13, switch_session = 14, switch_result = 15, switch_commit = 16, switch_cancel = 17, preview = 18, rename = 19, renamed = 20, detach_current = 21, attach_readonly = 22, switch_readonly = 23, preview_scroll = 24, workspace = 25, workspace_attach = 26, kill_current = 27 };
pub const Rename = struct { name: []const u8, new_name: []const u8, expected_id: ?[]const u8 = null };
pub const SessionTarget = struct { name: []const u8, expected_id: []const u8 };
pub const PreviewOptions = struct { name: []const u8, size: sys.Size, expected_id: ?[]const u8 = null };
pub const PreviewScroll = struct { size: sys.Size, delta: i32 };
pub const client_marker_prefix = "IMX_CLIENT_CAPABILITIES=";
pub const client_marker = client_marker_prefix ++ "switch-v1";
pub const rename_marker_prefix = "IMX_CLIENT_RENAME=";
pub const rename_marker = rename_marker_prefix ++ "1";
pub const readonly_marker_prefix = "IMX_CLIENT_READ_ONLY=";
pub const readonly_marker = readonly_marker_prefix ++ "1";
pub const SessionInfo = struct { name: []const u8, pid: c_int, clients: usize, directory: []const u8, created: []const u8 };
pub const Message = struct { tag: Tag, payload: []const u8 };
pub const Attach = struct {
    size: sys.Size,
    name: []const u8,
    cwd: []const u8,
    shell: []const u8,
    environment: []const u8,

    pub fn decode(payload: []const u8) !Attach {
        if (payload.len < 5) return error.InvalidMessage;
        const size = try sys.Size.decode(payload[0..4]);
        var fields = std.mem.splitScalar(u8, payload[4..], 0);
        const name = fields.next() orelse return error.InvalidMessage;
        const cwd = fields.next() orelse return error.InvalidMessage;
        const shell = fields.next() orelse return error.InvalidMessage;
        const environment = fields.rest();
        if (environment.len == 0 or environment[environment.len - 1] != 0) return error.InvalidMessage;
        if (!std.fs.path.isAbsolute(cwd) or !std.fs.path.isAbsolute(shell)) return error.InvalidMessage;
        return .{ .size = size, .name = name, .cwd = cwd, .shell = shell, .environment = environment };
    }
};
// 工作区连接使用独立的请求类型，旧后台只能拒绝，不会忽略预期 ID 后按同名会话连接。
pub const WorkspaceAttach = struct {
    mode: Mode,
    expected_id: []const u8 = "",

    pub const Mode = enum(u8) {
        new = 1,
        restore = 2,
        read = 3,
        takeover = 4,
        attach = 5,
        observe = 6,
        switch_session = 7,

        pub fn byId(self: Mode) bool {
            return self == .restore or self == .read or self == .takeover;
        }

        pub fn readOnly(self: Mode) bool {
            return self == .read or self == .observe;
        }
    };

    pub fn sendRequest(self: WorkspaceAttach, fd: c_int, body: []const u8) !void {
        if (self.expected_id.len != @as(usize, if (self.mode.byId()) 32 else 0)) return error.InvalidSessionIdentity;
        const len = 1 + self.expected_id.len + body.len;
        if (len > max_payload) return error.EnvironmentTooLarge;
        try sys.writeAll(fd, &header(.workspace_attach, len), true);
        try sys.writeAll(fd, &.{@backingInt(self.mode)}, true);
        try sys.writeAll(fd, self.expected_id, true);
        try sys.writeAll(fd, body, true);
    }

    pub fn decode(payload: *[]const u8) !WorkspaceAttach {
        if (payload.len == 0) return error.InvalidMessage;
        const mode = std.enums.fromInt(Mode, payload.*[0]) orelse return error.InvalidMessage;
        const start: usize = if (mode.byId()) 33 else 1;
        if (payload.len < start) return error.InvalidMessage;
        const result = WorkspaceAttach{ .mode = mode, .expected_id = payload.*[1..start] };
        payload.* = payload.*[start..];
        return result;
    }
};

pub const WorkspaceReply = struct {
    id: [32]u8,
    read_only: bool,

    pub fn encode(self: WorkspaceReply) [33]u8 {
        return self.id ++ [1]u8{@intFromBool(self.read_only)};
    }

    pub fn decode(bytes: [33]u8) !WorkspaceReply {
        if (bytes[32] > 1) return error.InvalidMessage;
        for (bytes[0..32]) |byte| if (!std.ascii.isHex(byte)) return error.InvalidMessage;
        return .{ .id = bytes[0..32].*, .read_only = bytes[32] != 0 };
    }
};

pub const ListOptions = struct {
    table: bool = false,
    created_format: [:0]const u8 = sys.default_created_format,
    names_only: bool = false,
    prefix: []const u8 = "",
};

pub fn header(tag: Tag, length: usize) [8]u8 {
    std.debug.assert(length <= max_payload);
    var result: [8]u8 = undefined;
    std.mem.writeInt(u32, result[0..4], @intCast(length), .little);
    std.mem.writeInt(u16, result[4..6], @backingInt(tag), .little);
    std.mem.writeInt(u16, result[6..8], 1, .little);
    return result;
}

pub fn decodeHeader(bytes: *const [8]u8) !struct { tag: Tag, len: usize } {
    if (std.mem.readInt(u16, bytes[6..8], .little) != 1) return error.ProtocolVersionMismatch;
    const length = std.mem.readInt(u32, bytes[0..4], .little);
    if (length > max_payload) return error.MessageTooLarge;
    const tag = std.enums.fromInt(Tag, std.mem.readInt(u16, bytes[4..6], .little)) orelse return error.InvalidMessage;
    return .{ .tag = tag, .len = length };
}

pub fn send(fd: c_int, tag: Tag, payload: []const u8) !void {
    try sys.writeAll(fd, &header(tag, payload.len), true);
    try sys.writeAll(fd, payload, true);
}

pub const Reader = struct {
    bytes: std.ArrayList(u8) = .empty,
    offset: usize = 0,

    pub fn deinit(self: *Reader, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
    }

    pub fn empty(self: *const Reader) bool {
        return self.offset == self.bytes.items.len;
    }

    pub fn receive(self: *Reader, allocator: std.mem.Allocator, fd: c_int) !bool {
        if (self.offset != 0) {
            const left = self.bytes.items.len - self.offset;
            std.mem.copyForwards(u8, self.bytes.items[0..left], self.bytes.items[self.offset..]);
            self.bytes.items.len = left;
            self.offset = 0;
        }
        // 只读到当前帧的容量上限。流中紧跟的下一帧留给下一次读取。
        const available = max_payload + 8 - self.bytes.items.len;
        if (available == 0) return error.MessageTooLarge;
        var buffer: [4096]u8 = undefined;
        const n = (try sys.read(fd, buffer[0..@min(buffer.len, available)])) orelse return true;
        if (n == 0) return false;
        try self.bytes.appendSlice(allocator, buffer[0..n]);
        return true;
    }

    pub fn next(self: *Reader) !?Message {
        const remaining = self.bytes.items[self.offset..];
        if (remaining.len < 8) return null;
        const h = try decodeHeader(remaining[0..8]);
        if (remaining.len < h.len + 8) return null;
        self.offset += 8 + h.len;
        return .{ .tag = h.tag, .payload = remaining[8..][0..h.len] };
    }
};

pub const Queue = struct {
    bytes: std.ArrayList(u8) = .empty,
    offset: usize = 0,
    limit: usize = max_queue,

    pub fn growForScreen(self: *Queue, size: sys.Size) void {
        const required = @as(usize, size.cols) * size.rows * bytes_per_cell;
        self.limit = @max(self.limit, required);
    }

    pub fn deinit(self: *Queue, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
    }

    pub fn clear(self: *Queue) void {
        self.bytes.clearRetainingCapacity();
        self.offset = 0;
    }

    pub fn pending(self: *const Queue) []const u8 {
        return self.bytes.items[self.offset..];
    }

    fn reserve(self: *Queue, allocator: std.mem.Allocator, length: usize) !void {
        const left = self.pending().len;
        if (length > self.limit - left) return error.SlowClient;
        if (self.offset != 0 and self.bytes.items.len + length > @min(self.limit, self.bytes.capacity)) {
            std.mem.copyForwards(u8, self.bytes.items[0..left], self.pending());
            self.bytes.items.len = left;
            self.offset = 0;
        }
        try self.bytes.ensureUnusedCapacity(allocator, length);
    }

    pub fn append(self: *Queue, allocator: std.mem.Allocator, bytes: []const u8) !void {
        try self.reserve(allocator, bytes.len);
        self.bytes.appendSliceAssumeCapacity(bytes);
    }

    pub fn message(self: *Queue, allocator: std.mem.Allocator, tag: Tag, payload: []const u8) !void {
        if (payload.len > max_payload) return error.MessageTooLarge;
        const prefix = header(tag, payload.len);
        try self.reserve(allocator, prefix.len + payload.len);
        self.bytes.appendSliceAssumeCapacity(&prefix);
        self.bytes.appendSliceAssumeCapacity(payload);
    }

    pub fn flush(self: *Queue, fd: c_int, socket: bool) !void {
        if (self.pending().len == 0) return;
        self.offset += try sys.write(fd, self.pending(), socket);
        if (self.offset == self.bytes.items.len) self.clear();
    }
};

test "live output preserves its largest screen budget and rejects overflowing frames atomically" {
    var queue: Queue = .{};
    defer queue.deinit(std.testing.allocator);
    queue.growForScreen(.{ .cols = 80, .rows = 24 });
    try std.testing.expectEqual(256 * 1024, queue.limit);
    queue.growForScreen(.{ .cols = 100, .rows = 40 });
    try std.testing.expectEqual(512000, queue.limit);
    queue.growForScreen(.{ .cols = sys.Size.max_cols, .rows = sys.Size.max_rows });
    queue.growForScreen(.{ .cols = 1, .rows = 1 });
    try std.testing.expectEqual(max_output, queue.limit);
    try std.testing.expectEqual(0, queue.bytes.capacity);

    queue.limit = 12;
    try queue.append(std.testing.allocator, "data");
    try std.testing.expectError(error.SlowClient, queue.message(std.testing.allocator, .output, "x"));
    try std.testing.expectEqualStrings("data", queue.pending());
}

test "protocol validates versions and message limits" {
    const h = header(.attach, 42);
    const decoded = try decodeHeader(&h);
    try std.testing.expectEqual(Tag.attach, decoded.tag);
    try std.testing.expectEqual(@as(usize, 42), decoded.len);
    var bad = h;
    bad[6] = 2;
    try std.testing.expectError(error.ProtocolVersionMismatch, decodeHeader(&bad));
    std.mem.writeInt(u32, bad[0..4], max_payload + 1, .little);
    bad[6] = 1;
    try std.testing.expectError(error.MessageTooLarge, decodeHeader(&bad));
}

test "maximum payload followed immediately by another frame" {
    const allocator = std.testing.allocator;
    var pair: [2]c_int = undefined;
    _ = try sys.check(sys.c.socketpair(sys.c.AF_UNIX, sys.c.SOCK_STREAM | sys.c.SOCK_NONBLOCK, 0, &pair), "socketpair");
    defer sys.close(pair[0]);
    defer sys.close(pair[1]);
    var reader: Reader = .{};
    defer reader.deinit(allocator);
    try reader.bytes.appendSlice(allocator, &header(.output, max_payload));
    @memset(try reader.bytes.addManyAsSlice(allocator, max_payload - 1), 'a');
    try std.testing.expect(try reader.next() == null);
    try sys.writeAll(pair[0], "z" ++ header(.done, 0), true);
    try std.testing.expect(try reader.receive(allocator, pair[1]));
    const first = (try reader.next()).?;
    try std.testing.expectEqual(Tag.output, first.tag);
    try std.testing.expectEqual(max_payload, first.payload.len);
    try std.testing.expectEqual('z', first.payload[max_payload - 1]);
    try std.testing.expect(try reader.receive(allocator, pair[1]));
    try std.testing.expectEqual(Tag.done, (try reader.next()).?.tag);
}

test "queue reserves a complete frame before publishing the header" {
    var space: [16]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&space);
    const allocator = fixed.allocator();
    var queue: Queue = .{};
    defer queue.deinit(allocator);
    try queue.bytes.ensureTotalCapacityPrecise(allocator, space.len);
    try queue.append(allocator, "sentdata");
    queue.offset = 4;
    try std.testing.expectError(error.OutOfMemory, queue.message(allocator, .input, "too large"));
    try std.testing.expectEqualStrings("data", queue.pending());
    try queue.message(allocator, .input, "fits");
    try std.testing.expectEqualStrings("data" ++ header(.input, 4) ++ "fits", queue.pending());
}
