const std = @import("std");
const vaxis = @import("vaxis");
const vt = @import("ghostty-vt");
const sys = @import("sys.zig");
const c = sys.c;
const config = @import("config.zig");
const connection = @import("connection.zig");
const protocol = @import("protocol.zig");
const render = @import("pane_render.zig");

const Stream = @TypeOf(@as(*vt.Terminal, undefined).vtStream());

// 每个可见缩略图最多有一个未完成请求。没有输出变化时后台暂不回应，客户端也没有定时唤醒。
const Source = struct {
    allocator: std.mem.Allocator,
    fd: c_int,
    payload: []u8,
    queue: protocol.Queue = .{},
    reader: protocol.Reader = .{},
    next_request: ?i64 = null,
    term: vt.Terminal,
    stream: Stream,
    state: render.State = .{},
    cache: render.Cache = .{},
    ready: bool = false,

    fn open(allocator: std.mem.Allocator, io: std.Io, root: *const config.Config, options: protocol.PreviewOptions) !*Source {
        const fd = try connection.openExistingNonblocking(io, root, options.name);
        errdefer sys.close(fd);
        const payload = try std.json.Stringify.valueAlloc(allocator, options, .{ .emit_null_optional_fields = false });
        errdefer allocator.free(payload);
        const self = try allocator.create(Source);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .fd = fd,
            .payload = payload,
            .term = try vt.Terminal.init(io, allocator, .{
                .cols = options.size.cols,
                .rows = options.size.rows,
                .max_scrollback_lines = 0,
                .max_scrollback_bytes = 0,
            }),
            .stream = undefined,
        };
        errdefer self.term.deinit(allocator);
        try self.queue.message(allocator, .preview, payload);
        self.stream = self.term.vtStream();
        return self;
    }

    fn close(self: *Source) void {
        sys.close(self.fd);
        self.stream.deinit();
        self.term.deinit(self.allocator);
        self.state.deinit(self.allocator);
        self.cache.deinit(self.allocator);
        self.queue.deinit(self.allocator);
        self.reader.deinit(self.allocator);
        self.allocator.free(self.payload);
        self.allocator.destroy(self);
    }

    fn update(self: *Source, events: c_short, now: i64) !bool {
        if (events & (c.POLLHUP | c.POLLERR | c.POLLNVAL) != 0) return error.ConnectionClosed;
        if (self.next_request) |at| if (now >= at) {
            try self.queue.message(self.allocator, .preview, self.payload);
            self.next_request = null;
        };
        if (events & c.POLLOUT != 0) try self.queue.flush(self.fd, true);
        if (events & c.POLLIN == 0) return false;
        if (!try self.reader.receive(self.allocator, self.fd)) return error.ConnectionClosed;
        while (try self.reader.next()) |message| switch (message.tag) {
            .output => self.stream.nextSlice(message.payload),
            .done => {
                if (message.payload.len != 0 or self.stream.handler.semantic_failure) return error.InvalidMessage;
                try self.state.update(self.allocator, &self.term);
                self.ready = true;
                self.next_request = now + 100;
                return true;
            },
            else => return error.InvalidMessage,
        };
        return false;
    }
};

pub const Tile = struct {
    rect: render.Rect,
    title: []const u8,
    focused: bool,
    local_shell: bool,
    source: ?*Source = null,

    pub fn connect(self: *Tile, allocator: std.mem.Allocator, io: std.Io, root: *const config.Config, expected_id: ?[]const u8) void {
        self.source = Source.open(allocator, io, root, .{
            .name = self.title,
            .size = .{ .cols = self.rect.width - 2, .rows = self.rect.height - 2 },
            .expected_id = expected_id,
        }) catch null;
    }

    pub fn disconnect(self: *Tile) void {
        if (self.source) |source| source.close();
        self.source = null;
    }

    pub fn pollEvent(self: *const Tile, deadline: *sys.Deadline) c.struct_pollfd {
        const source = self.source orelse return sys.inactive;
        deadline.include(source.next_request);
        return sys.pollFd(source.fd, true, source.queue.pending().len > 0);
    }

    pub fn process(self: *Tile, event: c.struct_pollfd, now: i64) bool {
        const source = self.source orelse return false;
        return source.update(event.revents, now) catch {
            self.disconnect();
            return true;
        };
    }

    pub fn draw(self: *Tile, screen: *vaxis.Screen, color: vaxis.Color) !void {
        if (self.source) |source| if (source.ready) {
            return render.draw(source.allocator, &source.cache, screen, &source.term, &source.state, self.rect, .{ 0, 0 }, self.focused, false, color, self.title, true);
        };
        render.drawBorder(screen, self.rect, .{ 0, 0 }, self.focused, false, color, self.title);
        const message = if (self.local_shell) "Local shell" else if (self.source == null) "Unavailable" else "Loading...";
        if (self.rect.width >= message.len + 2) {
            for (message, 0..) |_, i| screen.writeCell(@intCast(self.rect.x + 1 + i), self.rect.y + 1, .{
                .char = .{ .grapheme = message[i..][0..1] },
                .style = .{ .dim = true },
            });
        }
    }
};
