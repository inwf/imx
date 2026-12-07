const std = @import("std");
const vaxis = @import("vaxis");
const vt = @import("ghostty-vt");
const sys = @import("sys.zig");
const c = sys.c;
const config = @import("config.zig");
const protocol = @import("protocol.zig");
const keyboard = @import("keyboard.zig");
const terminal = @import("terminal.zig");
const display = @import("display.zig");
const context = @import("pane_context.zig");
const render = @import("pane_render.zig");
const selection = @import("pane_selection.zig");
const reload = @import("reload.zig");
const DirectoryRequest = @import("pane_directory.zig").Request;
const Rect = render.Rect;
const Stream = @TypeOf(@as(*vt.Terminal, undefined).vtStream());
const Handler = @FieldType(Stream, "handler");
const Axis = enum { right, down };
const Direction = enum {
    left,
    right,
    up,
    down,

    fn opposite(self: Direction) Direction {
        return switch (self) {
            .left => .right,
            .right => .left,
            .up => .down,
            .down => .up,
        };
    }
};
const Resize = enum { grow, shrink };
const MouseMode = @FieldType(vt.input.MouseEncodeOptions, "event");

const CloseRequest = struct {
    fd: c_int,
    input: protocol.Queue = .{},
    reader: protocol.Reader = .{},

    fn deinit(self: *CloseRequest, allocator: std.mem.Allocator) void {
        sys.close(self.fd);
        self.input.deinit(allocator);
        self.reader.deinit(allocator);
    }
};

const Node = struct {
    rect: Rect,
    content: union(enum) {
        pane: *Pane,
        split: struct {
            axis: Axis,
            gap: u16 = 0,
            first: *Node,
            second: *Node,
            ratio: struct { first: u16 = 1, total: u16 = 2 } = .{},
        },
    },

    fn minimum(self: *const Node) sys.Size {
        return switch (self.content) {
            .pane => .{ .cols = 12, .rows = 5 },
            .split => |split| blk: {
                const a = split.first.minimum();
                const b = split.second.minimum();
                break :blk if (split.axis == .right) .{ .cols = a.cols + split.gap + b.cols, .rows = @max(a.rows, b.rows) } else .{ .cols = @max(a.cols, b.cols), .rows = a.rows + split.gap + b.rows };
            },
        };
    }

    fn arrange(self: *Node, rect: Rect) void {
        self.rect = rect;
        switch (self.content) {
            .pane => |pane| pane.rect = rect,
            .split => |split| {
                var first = rect;
                var second = rect;
                const a = split.first.minimum();
                const b = split.second.minimum();
                if (split.axis == .right) {
                    const available = rect.width - split.gap;
                    first.width = std.math.clamp(@as(u16, @intCast(@as(u32, available) * split.ratio.first / split.ratio.total)), a.cols, available - b.cols);
                    second.x += first.width + split.gap;
                    second.width = available - first.width;
                } else {
                    const available = rect.height - split.gap;
                    first.height = std.math.clamp(@as(u16, @intCast(@as(u32, available) * split.ratio.first / split.ratio.total)), a.rows, available - b.rows);
                    second.y += first.height + split.gap;
                    second.height = available - first.height;
                }
                split.first.arrange(first);
                split.second.arrange(second);
            },
        }
    }

    fn reloadGaps(self: *Node, horizontal: u16, vertical: u16, apply: bool) !sys.Size {
        if (self.content == .pane) return .{ .cols = 12, .rows = 5 };
        const split = &self.content.split;
        const a = try split.first.reloadGaps(horizontal, vertical, apply);
        const b = try split.second.reloadGaps(horizontal, vertical, apply);
        const gap = if (split.axis == .right) horizontal else vertical;
        const size: sys.Size = if (split.axis == .right)
            .{ .cols = a.cols + gap + b.cols, .rows = @max(a.rows, b.rows) }
        else
            .{ .cols = @max(a.cols, b.cols), .rows = a.rows + gap + b.rows };
        size.validate() catch return error.ReloadLayoutTooLarge;
        if (apply) split.gap = gap;
        return size;
    }

    fn separator(self: *Node, x: i32, y: i32) ?*Node {
        if (!self.rect.contains(x, y)) return null;
        return switch (self.content) {
            .pane => null,
            .split => |split| blk: {
                const coordinate = if (split.axis == .right) x else y;
                const boundary = if (split.axis == .right) split.second.rect.x else split.second.rect.y;
                if (coordinate >= @as(i32, boundary) - split.gap - 1 and coordinate <= boundary) break :blk self;
                break :blk split.first.separator(x, y) orelse split.second.separator(x, y);
            },
        };
    }

    fn resizeTo(self: *Node, x: i32, y: i32, grab_offset: i32) bool {
        const split = self.content.split;
        return self.resizeFirst((if (split.axis == .right) x - self.rect.x else y - self.rect.y) - grab_offset - split.gap);
    }

    fn extent(self: *const Node, axis: Axis) u16 {
        return if (axis == .right) self.rect.width else self.rect.height;
    }

    const Edge = struct { span: i32, shrinkable: i32 };

    fn measureEdge(self: *const Node, axis: Axis, start: bool, cross: i32) Edge {
        if (self.content == .pane) {
            const span: i32 = self.extent(axis);
            const minimum_size = self.minimum();
            return .{ .span = span, .shrinkable = span - (if (axis == .right) minimum_size.cols else minimum_size.rows) };
        }
        const split = self.content.split;
        if (split.axis == axis) return (if (start) split.first else split.second).measureEdge(axis, start, cross);

        // 共用这条边的窗格一起缩放，点击位置决定用哪个窗格计算中点。
        const first = split.first.measureEdge(axis, start, cross);
        const second = split.second.measureEdge(axis, start, cross);
        const boundary: i32 = if (axis == .right) split.second.rect.y else split.second.rect.x;
        return .{
            .span = if (cross < boundary - split.gap / 2) first.span else second.span,
            .shrinkable = @min(first.shrinkable, second.shrinkable),
        };
    }

    fn resizeEdge(self: *Node, axis: Axis, start: bool, growth: i32) void {
        if (self.content == .pane) return;
        const split = &self.content.split;
        if (split.axis != axis) {
            split.first.resizeEdge(axis, start, growth);
            split.second.resizeEdge(axis, start, growth);
            return;
        }
        // 只改变靠近分隔线的子区域，把另一侧的尺寸保留在新比例中。
        const first: i32 = split.first.extent(axis);
        const available: i32 = self.extent(axis) - split.gap;
        split.ratio = .{ .first = @intCast(first + if (start) growth else 0), .total = @intCast(available + growth) };
        (if (start) split.first else split.second).resizeEdge(axis, start, growth);
    }

    fn centerSeparator(self: *Node, x: i32, y: i32) void {
        const split = &self.content.split;
        const axis = split.axis;
        const cross = if (axis == .right) y else x;
        const a = split.first.measureEdge(axis, false, cross);
        const b = split.second.measureEdge(axis, true, cross);
        const desired = @divFloor(b.span - a.span, 2);
        const growth = std.math.clamp(desired, -a.shrinkable, b.shrinkable);
        if (growth != 0) {
            _ = self.resizeFirst(@as(i32, split.first.extent(axis)) + growth);
            split.first.resizeEdge(axis, false, growth);
            split.second.resizeEdge(axis, true, -growth);
        }
        if (a.span == split.first.extent(axis) and b.span == split.second.extent(axis) and growth == desired) {
            split.ratio = .{};
        }
    }

    fn resizeFirst(self: *Node, desired: i32) bool {
        const split = &self.content.split;
        const horizontal = split.axis == .right;
        const a = split.first.minimum();
        const b = split.second.minimum();
        const total = (if (horizontal) self.rect.width else self.rect.height) - split.gap;
        const first: u16 = @intCast(std.math.clamp(desired, if (horizontal) a.cols else a.rows, total - (if (horizontal) b.cols else b.rows)));
        if (first == (if (horizontal) split.first.rect.width else split.first.rect.height)) return false;
        split.ratio = .{ .first = first, .total = total };
        return true;
    }

    fn resizeTarget(self: *Node, pane: *Pane, edge: Direction) ?*Node {
        if (self.content == .pane) return null;
        const split = self.content.split;
        const first = split.first.find(pane) != null;
        const child = if (first) split.first else split.second;
        if (child.resizeTarget(pane, edge)) |target| return target;
        const axis: Axis = if (edge == .left or edge == .right) .right else .down;
        const before = edge == .left or edge == .up;
        return if (split.axis == axis and first != before) self else null;
    }

    fn find(self: *Node, pane: *Pane) ?*Node {
        return switch (self.content) {
            .pane => |value| if (value == pane) self else null,
            .split => |split| split.first.find(pane) orelse split.second.find(pane),
        };
    }

    fn remove(self: *Node, allocator: std.mem.Allocator, pane: *Pane) bool {
        switch (self.content) {
            .pane => |value| return value == pane,
            .split => |split| {
                const gone, const kept = if (split.first.remove(allocator, pane)) .{ split.first, split.second } else if (split.second.remove(allocator, pane)) .{ split.second, split.first } else return false;
                self.content = kept.content;
                allocator.destroy(gone);
                allocator.destroy(kept);
                return false;
            },
        }
    }

    fn deinit(self: *Node, allocator: std.mem.Allocator) void {
        if (self.content == .split) {
            self.content.split.first.deinit(allocator);
            self.content.split.second.deinit(allocator);
        }
        allocator.destroy(self);
    }
};

const Pane = struct {
    app: *App,
    id: usize,
    number: usize,
    pid: c.pid_t = 0,
    exit_status: ?c_int = null,
    fd: c_int = -1,
    listener: c_int,
    control: ?c_int = null,
    options_pending: bool = false,
    attached: ?std.json.Parsed(context.State) = null,
    address: []u8,
    cwd: []u8,
    initial: bool,
    rect: Rect,
    term: vt.Terminal,
    stream: Stream,
    state: render.State = .{},
    render_cache: render.Cache = .{},
    render_pending: bool = true,
    awaiting_input_output: bool = false,
    selection: selection.State = .{},
    hold_until: ?i64 = null,
    input: protocol.Queue = .{},
    detaching: bool = false,
    response_error: ?anyerror = null,
    close_requested: bool = false,
    closing: ?CloseRequest = null,
    directory_request: ?DirectoryRequest = null,
    directory_source: ?usize = null,
    starting: ?struct { fd: c_int, deadline: i64 } = null,

    fn deinit(self: *Pane) void {
        const allocator = self.app.allocator;
        if (self.fd >= 0) sys.close(self.fd);
        if (self.pid != 0) @import("server.zig").terminateSession(self.pid) catch @panic("failed to terminate pane processes");
        if (self.control) |fd| sys.close(fd);
        if (self.attached) |state| state.deinit();
        if (self.closing) |*request| request.deinit(allocator);
        if (self.directory_request) |*request| request.deinit(allocator);
        if (self.starting) |startup| sys.close(startup.fd);
        sys.close(self.listener);
        self.stream.deinit();
        self.selection.deinit(&self.term);
        self.term.deinit(allocator);
        self.state.deinit(allocator);
        self.render_cache.deinit(allocator);
        self.input.deinit(allocator);
        allocator.free(self.address);
        allocator.free(self.cwd);
        allocator.destroy(self);
    }

    fn spawn(self: *Pane, session: ?[]const u8, deadline: i64) !void {
        const app = self.app;
        const allocator = app.allocator;
        var environment = try app.environ.createMap(allocator);
        defer environment.deinit();
        _ = environment.swapRemove("IMX_SESSION");
        _ = environment.swapRemove(@import("session_identity.zig").variable);
        try environment.put(context.variable, self.address);
        try environment.put(context.readonly_variable, "1");
        try environment.put(context.workspace_variable, app.reload_listener.address);
        var envp: std.ArrayList(?[*:0]const u8) = .empty;
        defer {
            for (envp.items) |entry| if (entry) |value| allocator.free(std.mem.span(value));
            envp.deinit(allocator);
        }
        var iterator = environment.iterator();
        while (iterator.next()) |entry| try envp.append(allocator, (try std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0)).ptr);
        try envp.append(allocator, null);
        const shell = config.env("SHELL") orelse "/bin/sh";
        const executable = try allocator.dupeSentinel(u8, if (session != null) app.executable else shell, 0);
        defer allocator.free(executable);
        const cwd = try allocator.dupeSentinel(u8, self.cwd, 0);
        defer allocator.free(cwd);
        const name = try allocator.dupeSentinel(u8, session orelse "", 0);
        defer allocator.free(name);
        const attach_argv = [_:null]?[*:0]const u8{ executable, if (app.initial_read_only) "read" else "attach", "--", name };
        const shell_argv = [_:null]?[*:0]const u8{ executable, "-l" };
        var ready: [2]c_int = undefined;
        _ = try sys.check(c.pipe2(&ready, c.O_CLOEXEC | c.O_NONBLOCK), "pipe2(pane readiness)");
        errdefer sys.close(ready[0]);
        defer sys.close(ready[1]);
        var size: c.struct_winsize = .{ .ws_row = self.term.rows, .ws_col = self.term.cols, .ws_xpixel = 0, .ws_ypixel = 0 };
        const pid = try sys.check(c.forkpty(&self.fd, null, &app.termios, &size), "forkpty(pane)");
        if (pid == 0) {
            sys.close(ready[0]);
            if (c.dup3(ready[1], 3, c.O_CLOEXEC) < 0) c._exit(126);
            if (std.os.linux.errno(std.os.linux.close_range(4, std.math.maxInt(c_int), .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) c._exit(126);
            sys.unblockSignals() catch c._exit(126);
            const argv: [*:null]const ?[*:0]const u8 = if (session != null) &attach_argv else &shell_argv;
            if (c.chdir(cwd) == 0) _ = c.execve(executable, @ptrCast(argv), @ptrCast(envp.items.ptr));
            const failure = c.__errno_location().*;
            _ = c.write(3, &failure, @sizeOf(c_int));
            c._exit(126);
        }
        self.pid = pid;
        self.exit_status = null;
        errdefer {
            sys.close(self.fd);
            self.fd = -1;
            @import("server.zig").terminateSession(pid) catch @panic("failed to clean up pane process");
            self.pid = 0;
        }
        _ = try sys.nonblocking(self.fd, true);
        _ = try sys.check(c.fcntl(self.fd, c.F_SETFD, c.FD_CLOEXEC), "fcntl(pane)");
        self.starting = .{ .fd = ready[0], .deadline = deadline };
    }

    fn directory(self: *Pane) ![]u8 {
        const app = self.app;
        var path: [64]u8 = undefined;
        const link = try std.fmt.bufPrint(&path, "/proc/{d}/cwd", .{self.pid});
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const length = try std.Io.Dir.readLinkAbsolute(app.io, link, &buffer);
        return app.allocator.dupe(u8, buffer[0..length]);
    }

    fn pollStartup(self: *Pane, query_events: c_short, startup_events: c_short, now: i64) !void {
        const allocator = self.app.allocator;
        if (self.directory_request) |*request| {
            if (now >= request.deadline) return error.SessionDirectoryTimeout;
            if (query_events & c.POLLOUT != 0) try request.output.flush(request.fd, true);
            if (query_events & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) {
                if (try request.read(allocator, self.app.io)) |path| {
                    var transferred = false;
                    defer if (!transferred) allocator.free(path);
                    if (self.directory_source) |id| for (self.app.panes.items) |source| {
                        if (source.id != id) continue;
                        if (source.attached) |state| if (std.mem.eql(u8, state.value.session, request.name)) {
                            const remembered = try allocator.dupe(u8, path);
                            allocator.free(source.cwd);
                            source.cwd = remembered;
                        };
                    };
                    const deadline = request.deadline;
                    request.deinit(allocator);
                    self.directory_request = null;
                    allocator.free(self.cwd);
                    self.cwd = path;
                    transferred = true;
                    return self.spawn(null, deadline);
                }
            }
        }
        if (self.starting) |startup| {
            if (now >= startup.deadline) return error.PaneStartTimeout;
            if (startup_events & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) {
                var failure: c_int = undefined;
                if (try sys.read(startup.fd, std.mem.asBytes(&failure))) |n| {
                    if (n != 0) return error.PaneExecFailed;
                    sys.close(startup.fd);
                    self.starting = null;
                    if (self.app.visible(self)) self.app.dirty = true;
                }
            }
        }
    }

    fn prepareClose(self: *Pane, state: context.State) !?CloseRequest {
        std.debug.assert(!state.read_only);
        const app = self.app;
        var root = try config.Config.initPath(app.allocator, app.io, state.directory);
        defer root.deinit();
        const fd = @import("connection.zig").open(app.allocator, app.io, &root, state.session, false) catch |err| switch (err) {
            error.SessionNotFound => return null,
            else => return err,
        };
        var request: CloseRequest = .{ .fd = fd };
        errdefer request.deinit(app.allocator);
        _ = try sys.nonblocking(fd, true);
        try request.input.message(app.allocator, .kill, state.session);
        return request;
    }

    fn flushOptions(self: *Pane) !void {
        if (!self.options_pending) return;
        const packet = self.app.configuration_packet.?;
        const count = sys.write(self.control.?, packet, true) catch |err| switch (err) {
            error.ConnectionClosed => {
                self.options_pending = false;
                return;
            },
            else => return err,
        };
        if (count == 0) return;
        if (count != packet.len) return error.InvalidMessage;
        self.options_pending = false;
    }
};

const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    executable: []const u8,
    termios: c.struct_termios,
    size: sys.Size,
    panes: std.ArrayList(*Pane) = .empty,
    next_id: usize = 1,
    root: *Node = undefined,
    focused: *Pane = undefined,
    mouse_pane: ?*Pane = null,
    mouse_enabled: bool,
    confirm_session_close: bool,
    mouse_mode: MouseMode = .none,
    resize_drag: ?struct { node: ?*Node, grab_offset: i32, pending: ?[2]i32 = null } = null,
    separator_click: ?struct { node: *Node, x: i32, y: i32, time: i64, repeated: bool } = null,
    selection_drag: ?struct { pane: ?*Pane } = null,
    zoomed: bool = false,
    dirty: bool = false,
    repaint: bool = true,
    next_frame: i64 = 0,
    frame_writer: std.Io.Writer.Allocating,
    offset: [2]u16 = .{ 0, 0 },
    vx: vaxis.Vaxis,
    focused_border_color: vaxis.Color,
    horizontal_gap: u16,
    vertical_gap: u16,
    output: protocol.Queue = .{ .limit = 16 * 1024 * 1024 },
    keys: keyboard.Input,
    keyboard_flags: u5 = 5,
    status: ?[]u8 = null,
    confirmation: ?struct { pane: *Pane, request: CloseRequest } = null,
    prompt_buffer: [160]u8 = undefined,
    initial_read_only: bool = false,
    reload_listener: *reload.Listener,
    configuration_packet: ?[]u8 = null,

    fn reloadConfiguration(self: *App) !void {
        var diagnostics: std.Io.Writer.Allocating = .init(self.allocator);
        defer diagnostics.deinit();
        var preferences = @import("settings.zig").load(self.allocator, self.io, .{ .required = true, .diagnostics = &diagnostics.writer }) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (err != error.RequestFailed) try diagnostics.writer.print("imx: {s}\n", .{@errorName(err)});
            return self.reload_listener.respond(self.allocator, diagnostics.written());
        };
        defer preferences.deinit(self.allocator);
        for (self.panes.items) |pane| if (pane.attached) |state| {
            if (!state.value.reloadable) return self.reload_listener.respond(self.allocator, "imx: ReloadUnsupportedByClient\n");
        };
        const gaps_changed = self.horizontal_gap != preferences.horizontal_gap or self.vertical_gap != preferences.vertical_gap;
        if (gaps_changed) _ = self.root.reloadGaps(preferences.horizontal_gap, preferences.vertical_gap, false) catch {
            return self.reload_listener.respond(self.allocator, "imx: Pane gaps exceed the supported layout size (ReloadLayoutTooLarge).\n");
        };
        const packet = try std.json.Stringify.valueAlloc(self.allocator, context.Options{ .keybindings = preferences.keybindings, .mouse_enabled = preferences.mouse_enabled }, .{});
        if (self.configuration_packet) |previous| self.allocator.free(previous);
        self.configuration_packet = packet;
        self.cancelResize();
        self.cancelSelection();
        self.mouse_pane = null;
        self.keys.bindings = preferences.keybindings;
        self.mouse_enabled = preferences.mouse_enabled;
        self.confirm_session_close = preferences.confirm_session_close;
        if (!self.confirm_session_close) self.cancelConfirmation(self.focused);
        const rgb = preferences.focused_border_color;
        self.focused_border_color = .{ .rgb = .{ rgb.r, rgb.g, rgb.b } };
        self.horizontal_gap = preferences.horizontal_gap;
        self.vertical_gap = preferences.vertical_gap;
        for (self.panes.items) |pane| if (pane.attached) |*state| {
            state.value.detach = preferences.keybindings.detach;
            pane.options_pending = true;
        };
        if (gaps_changed) {
            _ = try self.root.reloadGaps(self.horizontal_gap, self.vertical_gap, true);
            try self.arrange();
        }
        self.dirty = true;
        self.repaint = true;
        return self.reload_listener.respond(self.allocator, "ok");
    }

    fn visible(self: *const App, pane: *const Pane) bool {
        return !self.zoomed or pane == self.focused;
    }

    fn setZoom(self: *App, enabled: bool) !void {
        if (self.zoomed == enabled or (enabled and self.panes.items.len < 2)) return;
        self.cancelResize();
        self.cancelSelection();
        self.mouse_pane = null;
        self.zoomed = enabled;
        try self.arrange();
    }

    fn availableNumber(self: *const App) usize {
        var number: usize = 0;
        candidate: while (true) : (number += 1) {
            for (self.panes.items) |pane| if (pane.number == number) continue :candidate;
            return number;
        }
    }

    fn create(self: *App, cwd: []const u8, size: sys.Size, session: ?[]const u8, request: ?DirectoryRequest) !*Pane {
        try self.panes.ensureUnusedCapacity(self.allocator, 1);
        const pane = try self.allocator.create(Pane);
        errdefer self.allocator.destroy(pane);
        const address = try std.fmt.allocPrint(self.allocator, "imx-{d}-{d}", .{ c.getpid(), self.next_id });
        errdefer self.allocator.free(address);
        const path = try self.allocator.dupe(u8, cwd);
        errdefer self.allocator.free(path);
        const listener = try context.listen(address);
        errdefer sys.close(listener);
        pane.* = .{ .app = self, .id = self.next_id, .number = self.availableNumber(), .listener = listener, .address = address, .cwd = path, .initial = session != null, .rect = .{ .width = size.cols, .height = size.rows }, .term = try terminal.init(self.allocator, self.io, size), .stream = undefined };
        pane.stream = pane.term.vtStream();
        errdefer {
            pane.stream.deinit();
            pane.term.deinit(self.allocator);
        }
        enableEffects(pane);
        if (request == null) try pane.spawn(session, try sys.monotonicMilliseconds() + 2000);
        pane.directory_request = request;
        self.panes.appendAssumeCapacity(pane);
        self.next_id += 1;
        return pane;
    }

    fn arrange(self: *App) !void {
        const minimum = self.root.minimum();
        const canvas: Rect = .{ .width = @max(self.size.cols, minimum.cols), .height = @max(self.size.rows, minimum.rows) };
        self.root.arrange(canvas);
        if (self.zoomed) {
            const focused_minimum = self.root.find(self.focused).?.minimum();
            self.focused.rect = .{ .width = @max(self.size.cols, focused_minimum.cols), .height = @max(self.size.rows, focused_minimum.rows) };
        }
        self.updateOffset();
        for (self.panes.items) |pane| {
            if (!self.visible(pane)) continue;
            const size: sys.Size = .{ .cols = pane.rect.width - 2, .rows = pane.rect.height - 2 };
            if (pane.term.cols != size.cols or pane.term.rows != size.rows) {
                if (pane.fd >= 0) try size.set(pane.fd);
                try pane.stream.handler.resize(.{ .cols = size.cols, .rows = size.rows });
                pane.render_pending = true;
            }
        }
        self.dirty = true;
        self.repaint = true;
        self.next_frame = 0;
    }

    fn updateOffset(self: *App) void {
        const previous = self.offset;
        const canvas = if (self.zoomed) self.focused.rect else self.root.rect;
        const active = self.focused.rect;
        const dragging = if (self.resize_drag) |drag| drag.node != null else false;
        self.offset = .{
            @min(if (dragging) self.offset[0] else active.x, canvas.width - self.size.cols),
            @min(if (dragging) self.offset[1] else active.y, canvas.height - self.size.rows),
        };
        if (!std.meta.eql(previous, self.offset)) self.repaint = true;
    }

    fn focus(self: *App, pane: *Pane) !void {
        if (self.focused == pane) return;
        try self.setZoom(false);
        self.cancelResize();
        self.cancelSelection();
        if (!self.mouse_enabled) self.mouse_pane = null;
        if (self.focused.term.modes.get(.focus_event)) try self.focused.input.append(self.allocator, "\x1b[O");
        self.focused = pane;
        if (pane.term.modes.get(.focus_event)) try pane.input.append(self.allocator, "\x1b[I");
        self.updateOffset();
        self.dirty = true;
        self.next_frame = 0;
    }

    fn focusDirection(self: *App, direction: Direction) !void {
        const active = if (self.zoomed) self.root.find(self.focused).?.rect else self.focused.rect;
        const horizontal = direction == .left or direction == .right;
        const backward = direction == .left or direction == .up;
        const start: i32 = if (horizontal) active.x else active.y;
        const end = start + @as(i32, if (horizontal) active.width else active.height);
        const cross_start: i32 = if (horizontal) active.y else active.x;
        const cross_end = cross_start + @as(i32, if (horizontal) active.height else active.width);
        const center = cross_start + cross_end;
        var target: ?*Pane = null;
        var best: [3]u32 = @splat(std.math.maxInt(u32));
        for (self.panes.items) |pane| {
            if (pane == self.focused) continue;
            const rect = pane.rect;
            const other_start: i32 = if (horizontal) rect.x else rect.y;
            const other_end = other_start + @as(i32, if (horizontal) rect.width else rect.height);
            const gap = if (backward) start - other_end else other_start - end;
            const other_cross_start: i32 = if (horizontal) rect.y else rect.x;
            const other_cross_end = other_cross_start + @as(i32, if (horizontal) rect.height else rect.width);
            if (gap < 0 or other_cross_start >= cross_end or other_cross_end <= cross_start) continue;
            const score: [3]u32 = .{
                @intCast(gap),
                @intCast(@max(0, @max(other_cross_start * 2 - center, center - other_cross_end * 2))),
                @abs(center - other_cross_start - other_cross_end),
            };
            if (std.mem.order(u32, &score, &best) == .lt) {
                best = score;
                target = pane;
            }
        }
        if (target) |pane| try self.focus(pane);
    }

    fn focusNumber(self: *App, number: usize) !void {
        for (self.panes.items) |pane| {
            if (pane.number == number) return self.focus(pane);
        }
    }

    fn resizePane(self: *App, direction: Direction, resize: Resize) !void {
        if (self.focused.close_requested) return;
        try self.setZoom(false);
        const horizontal = direction == .left or direction == .right;
        const edge = if (resize == .grow) direction else direction.opposite();
        const target = self.root.resizeTarget(self.focused, edge) orelse return;
        self.cancelResize();
        self.cancelSelection();
        const first = target.content.split.first.rect;
        const current: i32 = if (horizontal) first.width else first.height;
        const step: i32 = if (direction == .left or direction == .up) -1 else 1;
        if (target.resizeFirst(current + step)) try self.arrange();
    }

    fn remove(self: *App, index: usize) !void {
        self.cancelResize();
        self.cancelSelection();
        const pane = self.panes.items[index];
        self.cancelConfirmation(pane);
        if (self.panes.items.len > 1) _ = self.root.remove(self.allocator, pane);
        _ = self.panes.orderedRemove(index);
        if (pane == self.focused or self.panes.items.len < 2) self.zoomed = false;
        if (self.mouse_pane == pane) self.mouse_pane = null;
        if (self.panes.items.len > 0 and self.focused == pane) self.focused = self.panes.items[@min(index, self.panes.items.len - 1)];
        pane.deinit();
        if (self.panes.items.len > 0) try self.arrange();
    }

    fn closeRequested(self: *App) !void {
        for (self.panes.items, 0..) |pane, index| {
            if (!pane.close_requested or pane.closing != null or pane.detaching) continue;
            if (pane.attached) |state| {
                if (!state.value.read_only) {
                    if (self.confirm_session_close and self.focused != pane) {
                        pane.close_requested = false;
                        continue;
                    }
                    if (self.confirmation != null) continue;
                    if (try pane.prepareClose(state.value)) |request| {
                        if (!self.confirm_session_close) {
                            pane.closing = request;
                            try self.setZoom(false);
                            continue;
                        }
                        self.cancelResize();
                        self.cancelSelection();
                        self.confirmation = .{ .pane = pane, .request = request };
                        self.dirty = true;
                        continue;
                    }
                }
            } else if (pane.initial and pane.exit_status == null) continue;
            try self.remove(index);
            break;
        }
    }

    fn cancelConfirmation(self: *App, pane: *Pane) void {
        if (self.confirmation == null or self.confirmation.?.pane != pane) return;
        self.confirmation.?.request.deinit(self.allocator);
        self.confirmation = null;
        pane.close_requested = false;
        self.dirty = true;
        self.repaint = true;
    }

    fn split(self: *App, axis: Axis) !void {
        const selected = self.focused;
        if (selected.directory_request != null or selected.starting != null) return self.message("This pane is still starting.");
        try self.setZoom(false);
        const rect = selected.rect;
        const gap = if (axis == .right) self.horizontal_gap else self.vertical_gap;
        if (rect.width > self.size.cols or rect.height > self.size.rows or rect.width < (if (axis == .right) 24 + gap else 12) or rect.height < (if (axis == .down) 10 + gap else 5)) {
            try self.message("Not enough space to split this pane.");
            return;
        }
        var request: ?DirectoryRequest = null;
        defer if (request) |*pending| pending.deinit(self.allocator);
        if (selected.attached) |state| {
            request = DirectoryRequest.init(self.allocator, self.io, state.value) catch |err| return self.splitFailure(err);
        } else {
            const path = selected.directory() catch |err| return self.splitFailure(err);
            self.allocator.free(selected.cwd);
            selected.cwd = path;
        }
        const node = self.root.find(selected).?;
        const first = try self.allocator.create(Node);
        var committed = false;
        defer if (!committed) self.allocator.destroy(first);
        const second = try self.allocator.create(Node);
        defer if (!committed) self.allocator.destroy(second);
        const pane = self.create(selected.cwd, .{ .cols = rect.width - 2, .rows = rect.height - 2 }, null, request) catch |err| return self.splitFailure(err);
        request = null;
        pane.directory_source = selected.id;
        first.* = .{ .rect = rect, .content = .{ .pane = selected } };
        second.* = .{ .rect = rect, .content = .{ .pane = pane } };
        self.cancelResize();
        self.cancelSelection();
        node.content = .{ .split = .{ .axis = axis, .gap = gap, .first = first, .second = second } };
        committed = true;
        try self.arrange();
        try self.focus(pane);
    }

    fn splitFailure(self: *App, err: anyerror) !void {
        if (err == error.OutOfMemory) return err;
        var buffer: [160]u8 = undefined;
        try self.message(try std.fmt.bufPrint(&buffer, "Cannot start pane: {s}.", .{@errorName(err)}));
    }

    fn message(self: *App, text: []const u8) !void {
        if (self.status) |value| self.allocator.free(value);
        self.status = try self.allocator.dupe(u8, text);
        self.dirty = true;
        self.repaint = true;
    }

    fn draw(self: *App) !void {
        const mouse_mode: MouseMode = if (self.mouse_enabled and self.focused.term.flags.mouse_event != .any) .button else self.focused.term.flags.mouse_event;
        if (mouse_mode != self.mouse_mode) {
            try self.output.append(self.allocator, "\x1b[?9l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l");
            try self.output.append(self.allocator, switch (mouse_mode) {
                .none => "",
                .x10 => "\x1b[?9h\x1b[?1006h",
                .normal => "\x1b[?1000h\x1b[?1006h",
                .button => "\x1b[?1002h\x1b[?1006h",
                .any => "\x1b[?1003h\x1b[?1006h",
            });
            self.mouse_mode = mouse_mode;
            if (mouse_mode == .none) self.mouse_pane = null;
        }
        const flags = self.focused.term.screens.active.kitty_keyboard.current().int() | @as(u5, 5);
        if (flags != self.keyboard_flags) {
            var buffer: [16]u8 = undefined;
            try self.output.append(self.allocator, try std.fmt.bufPrint(&buffer, "\x1b[={d}u", .{flags}));
            self.keyboard_flags = flags;
        }
        if (self.repaint) self.vx.screen.clear();
        for (self.panes.items) |pane| {
            if (!self.visible(pane)) continue;
            var title_buffer: [128]u8 = undefined;
            const title = try std.fmt.bufPrint(&title_buffer, " {d}: {s}{s} ", .{ pane.number, if (pane.directory_request != null or pane.starting != null) "starting" else if (pane.attached) |state| state.value.session else "shell", if (self.zoomed) " [zoom]" else "" });
            if (pane.hold_until == null and pane.render_pending) {
                try pane.state.update(self.allocator, &pane.term);
                pane.render_pending = false;
            }
            try render.draw(self.allocator, &pane.render_cache, &self.vx.screen, &pane.term, &pane.state, pane.rect, self.offset, pane == self.focused, self.zoomed, self.focused_border_color, title, self.repaint);
        }
        if (self.confirmation) |confirmation| {
            try self.drawConfirmation(confirmation.pane);
        } else if (self.status) |text| for (text[0..@min(text.len, self.size.cols)], 0..) |_, col| self.vx.screen.writeCell(@intCast(col), self.size.rows - 1, .{ .char = .{ .grapheme = text[col..][0..1] }, .style = .{ .fg = .{ .index = 0 }, .bg = .{ .index = 3 } } });
        self.frame_writer.clearRetainingCapacity();
        try self.vx.render(&self.frame_writer.writer);
        try self.output.append(self.allocator, self.frame_writer.written());
        self.dirty = false;
        self.repaint = false;
        self.next_frame = try sys.monotonicMilliseconds() + 16;
    }

    fn drawConfirmation(self: *App, pane: *Pane) !void {
        const rgb = self.focused_border_color.rgb;
        const background: vt.color.RGB = .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
        const black_contrast = background.contrast(.{ .r = 0, .g = 0, .b = 0 });
        const white_contrast = background.contrast(.{ .r = 255, .g = 255, .b = 255 });
        const style: vaxis.Style = .{
            .fg = .{ .rgb = if (black_contrast >= white_contrast) .{ 0, 0, 0 } else .{ 255, 255, 255 } },
            .bg = self.focused_border_color,
            .bold = true,
        };
        const cache = &pane.render_cache;
        render.drawTitle(&self.vx.screen, pane.rect, self.offset, cache.title[0..cache.title_len], style);
        self.vx.screen.cursor_vis = false;
        const width = self.size.cols;
        const height = self.size.rows;
        if (width == 0 or height == 0) return;
        const controls = "Enter: confirm  Esc: cancel";
        const message_text = try std.fmt.bufPrint(&self.prompt_buffer, "Terminate session {s} and its programs?  " ++ controls, .{pane.attached.?.value.session});
        if (message_text.len <= width) {
            self.drawPromptRow(height - 1, message_text, style);
            return;
        }
        const question = message_text[0 .. message_text.len - controls.len - 2];
        const hints: []const u8 = if (width >= controls.len) controls else "Enter:yes Esc:no";
        const lines = @min(height - 1, std.math.divCeil(usize, question.len, width) catch unreachable);
        for (0..lines) |line| {
            const start = line * width;
            self.drawPromptRow(@intCast(height - 1 - lines + line), question[start..@min(start + width, question.len)], style);
        }
        self.drawPromptRow(height - 1, hints, style);
    }

    fn drawPromptRow(self: *App, row: u16, text: []const u8, style: vaxis.Style) void {
        for (0..self.size.cols) |col| self.vx.screen.writeCell(@intCast(col), row, .{ .char = .{ .grapheme = if (col < text.len) text[col..][0..1] else " " }, .style = style });
    }

    fn finishDisplay(self: *App) !void {
        defer @import("client.zig").resetDisplay() catch {};
        if (self.panes.items.len == 0) return;
        self.cancelConfirmation(self.focused);
        self.output.bytes.clearRetainingCapacity();
        self.output.offset = 0;
        self.frame_writer.clearRetainingCapacity();
        try display.finish(&self.frame_writer.writer, self.size);
        try self.output.append(self.allocator, self.frame_writer.written());
        self.vx.queueRefresh();
        self.repaint = true;
        try self.draw();
        const deadline = try sys.monotonicMilliseconds() + 100;
        while (self.output.pending().len > 0) {
            var event: c.struct_pollfd = .{ .fd = 1, .events = c.POLLOUT, .revents = 0 };
            const remaining = deadline - try sys.monotonicMilliseconds();
            if (remaining <= 0) return error.RequestFailed;
            const ready = c.poll(&event, 1, @intCast(remaining));
            if (ready < 0 and c.__errno_location().* == c.EINTR) continue;
            if (try sys.check(ready, "poll(final pane output)") == 0) return error.RequestFailed;
            if (event.revents & (c.POLLHUP | c.POLLERR) != 0) return error.ConnectionClosed;
            try self.output.flush(1, false);
        }
    }

    fn copySelection(self: *App) !void {
        const screen = self.focused.term.screens.active;
        const selected = screen.selection orelse return;
        const text = try screen.selectionString(self.allocator, .{ .sel = selected });
        defer self.allocator.free(text);
        if (text.len == 0) return;
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();
        try self.vx.copyToSystemClipboard(&writer.writer, text, self.allocator);
        try self.output.append(self.allocator, writer.written());
    }

    fn input(self: *App, result: keyboard.Input.Result) !void {
        if (result.event == null and result.action == null and result.bytes.len == 0) return;
        const continues_resize = if (result.event) |event| event == .mouse and
            ((event.mouse.type == .drag and event.mouse.button == .left) or
                (event.mouse.type == .release and (event.mouse.button == .left or event.mouse.button == .none))) else false;
        if (!continues_resize) try self.flushResize();
        const pane = self.focused;
        const queued = pane.input.pending().len;
        defer if (pane.input.pending().len > queued) {
            pane.awaiting_input_output = true;
        };
        if (self.confirmation) |*confirmation| {
            const event = result.event orelse return;
            if (event != .key_press) return;
            self.next_frame = 0;
            const key = event.key_press;
            if (key.matchExact(vaxis.Key.escape, .{})) {
                self.cancelConfirmation(confirmation.pane);
            } else if (key.matchExact(vaxis.Key.enter, .{}) or key.matchExact(vaxis.Key.kp_enter, .{})) {
                pane.closing = confirmation.request;
                self.confirmation = null;
                self.dirty = true;
                self.repaint = true;
                try self.setZoom(false);
            }
            return;
        }
        if (result.event) |event| if (event == .mouse) {
            self.next_frame = 0;
            return self.handleMouse(event.mouse);
        };
        if (result.action) |action| {
            self.next_frame = 0;
            if (result.bytes.len != 0 and !pane.close_requested) try pane.input.append(self.allocator, result.bytes);
            switch (action) {
                .focus_left => return self.focusDirection(.left),
                .focus_right => return self.focusDirection(.right),
                .focus_up => return self.focusDirection(.up),
                .focus_down => return self.focusDirection(.down),
                .resize_left => return self.resizePane(.left, .grow),
                .resize_right => return self.resizePane(.right, .grow),
                .resize_up => return self.resizePane(.up, .grow),
                .resize_down => return self.resizePane(.down, .grow),
                .shrink_left => return self.resizePane(.left, .shrink),
                .shrink_right => return self.resizePane(.right, .shrink),
                .shrink_up => return self.resizePane(.up, .shrink),
                .shrink_down => return self.resizePane(.down, .shrink),
                .focus_0, .focus_1, .focus_2, .focus_3, .focus_4, .focus_5, .focus_6, .focus_7, .focus_8, .focus_9 => return self.focusNumber(@backingInt(action) - @backingInt(keyboard.Action.focus_0)),
                else => {},
            }
            if (pane.close_requested) return;
            switch (action) {
                .split_right => try self.split(.right),
                .split_down => try self.split(.down),
                .close_pane => {
                    pane.close_requested = true;
                },
                .zoom_pane => try self.setZoom(!self.zoomed),
                .select_all => {
                    self.cancelResize();
                    self.cancelSelection();
                    pane.selection.cancel(&pane.term);
                    const screen = pane.term.screens.active;
                    if (pane.attached != null and pane.attached.?.value.read_only) {
                        screen.clearSelection();
                        try pane.input.append(self.allocator, result.shortcut);
                    } else try selection.selectAll(&pane.term);
                    pane.render_pending = true;
                    self.dirty = true;
                },
                .copy_selection => {
                    if (pane.attached != null and pane.attached.?.value.read_only and pane.term.screens.active.selection == null) {
                        try pane.input.append(self.allocator, result.shortcut);
                    } else try self.copySelection();
                },
                else => unreachable,
            }
            return;
        }
        if (pane.close_requested) return;
        if (result.event) |event| {
            if (event == .key_press and pane.attached != null and pane.attached.?.value.detach.matches(event.key_press, result.bytes)) {
                pane.detaching = true;
                return pane.input.append(self.allocator, result.bytes);
            }
        }
        if (result.event) |event| switch (event) {
            .paste_start, .paste_end => {
                if (event == .paste_start) {
                    self.cancelSelection();
                    pane.selection.cancel(&pane.term);
                    pane.term.screens.active.clearSelection();
                    pane.render_pending = true;
                    self.dirty = true;
                }
                if (pane.term.modes.get(.bracketed_paste)) try pane.input.append(self.allocator, result.bytes);
                return;
            },
            .key_press, .key_release => {
                const key = if (event == .key_press) event.key_press else event.key_release;
                if (event == .key_release and self.keys.bindings.select_all.matches(key, result.bytes)) return;
                if (event == .key_press) {
                    self.cancelSelection();
                    pane.selection.cancel(&pane.term);
                    const screen = pane.term.screens.active;
                    if (screen.selection != null or screen.pages.viewport != .active) {
                        screen.clearSelection();
                        pane.term.scrollViewport(.bottom);
                        pane.render_pending = true;
                        self.dirty = true;
                        self.next_frame = 0;
                    }
                }
                if (event == .key_press and !pane.term.screens.active.kitty_keyboard.current().report_all and result.bytes.len > 0 and result.bytes[0] >= 0x20 and result.bytes[0] != 0x7f) {
                    return pane.input.append(self.allocator, result.bytes);
                }
                var writer: std.Io.Writer.Allocating = .init(self.allocator);
                defer writer.deinit();
                try encodeKey(&writer.writer, key, event == .key_release, &pane.term);
                try pane.input.append(self.allocator, writer.written());
                return;
            },
            .focus_in, .focus_out => {
                if (event == .focus_out) {
                    self.cancelResize();
                    self.cancelSelection();
                    if (!self.mouse_enabled) self.mouse_pane = null;
                }
                if (pane.term.modes.get(.focus_event)) try pane.input.append(self.allocator, result.bytes);
                return;
            },
            else => return,
        };
        try pane.input.append(self.allocator, result.bytes);
    }

    fn cancelResize(self: *App) void {
        self.separator_click = null;
        if (self.resize_drag) |*drag| drag.node = null;
    }

    fn flushResize(self: *App) !void {
        const drag = if (self.resize_drag) |*value| value else return;
        const position = drag.pending orelse return;
        drag.pending = null;
        const node = drag.node orelse return;
        if (node.resizeTo(position[0], position[1], drag.grab_offset)) try self.arrange();
    }

    fn cancelSelection(self: *App) void {
        if (self.selection_drag) |*drag| {
            if (drag.pane) |pane| pane.selection.cancel(&pane.term);
            drag.pane = null;
        }
    }

    fn handleMouse(self: *App, mouse: vaxis.Mouse) !void {
        const x: i32 = @as(i32, mouse.col) + self.offset[0];
        const y: i32 = @as(i32, mouse.row) + self.offset[1];
        if (!self.mouse_enabled) {
            const pane = self.focused;
            if (pane.term.flags.mouse_event == .none) return;
            const pressed = mouse.type == .press and (mouse.button == .left or mouse.button == .middle or mouse.button == .right);
            if (pressed) self.mouse_pane = null;
            const captured = self.mouse_pane == pane and (mouse.type == .drag or mouse.type == .release);
            if ((mouse.type == .drag or mouse.type == .release) and !captured) return;
            if (mouse.type == .release) self.mouse_pane = null;
            if (!captured and (x <= pane.rect.x or y <= pane.rect.y or x >= pane.rect.x + pane.rect.width - 1 or y >= pane.rect.y + pane.rect.height - 1)) return;
            if (pressed) self.mouse_pane = pane;
            return self.forwardMouse(pane, mouse, x, y);
        }
        if (mouse.type == .press and mouse.button != .left) self.separator_click = null;
        if (mouse.type == .press and mouse.button == .left) {
            const previous = if (self.resize_drag == null) self.separator_click else null;
            self.separator_click = null;
            self.resize_drag = null;
            self.cancelSelection();
            self.selection_drag = null;
            if (!self.zoomed) if (self.root.separator(x, y)) |node| {
                const divider = node.content.split;
                const now = try sys.monotonicMilliseconds();
                const repeated = if (previous) |click|
                    click.node == node and @abs(x - click.x) + @abs(y - click.y) <= 1 and now - click.time <= 400
                else
                    false;
                self.separator_click = .{ .node = node, .x = x, .y = y, .time = now, .repeated = repeated };
                self.mouse_pane = null;
                self.resize_drag = .{ .node = node, .grab_offset = if (divider.axis == .right) x - divider.second.rect.x else y - divider.second.rect.y };
                return;
            };
        }
        if (self.resize_drag) |drag| {
            const released = mouse.type == .release and (mouse.button == .left or mouse.button == .none);
            if ((mouse.type == .drag and mouse.button == .left) or released) {
                if (self.separator_click) |click| {
                    if (x != click.x or y != click.y) self.separator_click = null;
                }
                if (drag.node) |node| {
                    if (released and self.separator_click != null and self.separator_click.?.repeated) {
                        node.centerSeparator(x, y);
                        self.separator_click = null;
                    } else if (released) {
                        _ = node.resizeTo(x, y, drag.grab_offset);
                    } else {
                        self.resize_drag.?.pending = .{ x, y };
                    }
                }
                if (released) {
                    self.resize_drag = null;
                    try self.arrange();
                }
            }
            return;
        }
        if (self.selection_drag) |drag| {
            const released = mouse.type == .release and (mouse.button == .left or mouse.button == .none);
            if (drag.pane) |pane| {
                const px = x - pane.rect.x - 1;
                const py = y - pane.rect.y - 1;
                const now = try sys.monotonicMilliseconds();
                if (released) {
                    try pane.selection.release(&pane.term, px, py, now);
                } else if (mouse.type == .drag and mouse.button == .left) {
                    try pane.selection.move(&pane.term, px, py, now);
                }
                pane.render_pending = true;
                self.dirty = true;
            }
            if (released) self.selection_drag = null;
            return;
        }
        const captured = if (mouse.type == .drag or mouse.type == .release) self.mouse_pane else null;
        if (mouse.type == .release) self.mouse_pane = null;
        for (self.panes.items) |pane| {
            if (!self.visible(pane)) continue;
            if (captured) |target| {
                if (pane != target) continue;
            } else if (!pane.rect.contains(x, y)) continue;
            if (mouse.type == .press and (mouse.button == .left or mouse.button == .middle or mouse.button == .right)) self.mouse_pane = pane;
            if (mouse.type == .press and mouse.button == .left) try self.focus(pane);
            if (mouse.type == .press and mouse.button == .left and (pane.term.flags.mouse_event == .none or mouse.mods.shift)) {
                self.mouse_pane = null;
                const px = x - pane.rect.x - 1;
                const py = y - pane.rect.y - 1;
                if (px >= 0 and py >= 0 and px < pane.term.cols and py < pane.term.rows) {
                    try pane.selection.press(&pane.term, self.io, px, py);
                    pane.render_pending = true;
                    self.selection_drag = .{ .pane = pane };
                    self.dirty = true;
                }
                return;
            }
            if (pane.term.flags.mouse_event == .none and (mouse.button == .wheel_up or mouse.button == .wheel_down)) {
                pane.term.scrollViewport(.{ .delta = if (mouse.button == .wheel_up) -3 else 3 });
                pane.render_pending = true;
                self.dirty = true;
                return;
            }
            return self.forwardMouse(pane, mouse, x, y);
        }
    }

    fn forwardMouse(self: *App, pane: *Pane, mouse: vaxis.Mouse, x: i32, y: i32) !void {
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();
        var options = vt.input.MouseEncodeOptions.fromTerminal(&pane.term, .{ .screen = .{ .width = pane.term.cols, .height = pane.term.rows }, .cell = .{ .width = 1, .height = 1 }, .padding = .{} });
        options.any_button_pressed = mouse.type == .press or mouse.type == .drag;
        try vt.input.encodeMouse(&writer.writer, .{
            .action = switch (mouse.type) {
                .press => .press,
                .release => .release,
                .motion, .drag => .motion,
            },
            .button = switch (mouse.button) {
                .left => .left,
                .middle => .middle,
                .right => .right,
                .wheel_up => .four,
                .wheel_down => .five,
                .wheel_left => .six,
                .wheel_right => .seven,
                else => null,
            },
            .mods = .{ .shift = mouse.mods.shift, .ctrl = mouse.mods.ctrl, .alt = mouse.mods.alt },
            .pos = .{ .x = @floatFromInt(x - pane.rect.x - 1), .y = @floatFromInt(y - pane.rect.y - 1) },
        }, options);
        try pane.input.append(self.allocator, writer.written());
    }
};

fn enableEffects(pane: *Pane) void {
    pane.stream.handler.effects.write_pty = &writePty;
    pane.stream.handler.effects.device_attributes = &deviceAttributes;
    pane.stream.handler.effects.render_hold = &renderHold;
    pane.stream.handler.effects.clipboard_write = &writeClipboard;
    pane.stream.handler.effects.size = &paneSize;
}

fn paneSize(handler: *Handler) ?vt.size_report.Size {
    const pane: *Pane = @alignCast(@fieldParentPtr("term", handler.terminal));
    var size: c.struct_winsize = undefined;
    _ = sys.check(c.ioctl(0, c.TIOCGWINSZ, &size), "ioctl(pane geometry)") catch @panic("failed to read terminal geometry");
    return .{
        .rows = pane.term.rows,
        .columns = pane.term.cols,
        .cell_width = @as(u32, size.ws_xpixel) / pane.app.size.cols,
        .cell_height = @as(u32, size.ws_ypixel) / pane.app.size.rows,
    };
}

fn renderHold(handler: *Handler, held: bool) void {
    const pane: *Pane = @alignCast(@fieldParentPtr("term", handler.terminal));
    if (held) {
        pane.state.update(pane.app.allocator, &pane.term) catch @panic("failed to capture synchronized frame");
        pane.hold_until = (sys.monotonicMilliseconds() catch @panic("failed to read render clock")) + 1000;
    } else pane.hold_until = null;
    pane.render_pending = true;
    if (pane.app.visible(pane)) pane.app.dirty = true;
}

fn writeClipboard(handler: *Handler, request: vt.clipboard.Write) void {
    const pane: *Pane = @alignCast(@fieldParentPtr("term", handler.terminal));
    var writer: std.Io.Writer.Allocating = .init(pane.app.allocator);
    defer writer.deinit();
    const destination: u8 = switch (request.location) {
        .standard => 'c',
        .selection => 's',
        .primary => 'p',
        else => {
            request.reply(.unsupported);
            return;
        },
    };
    for (request.contents) |content| {
        if (!vt.clipboard.isTextMime(content.mime)) continue;
        const encoder = std.base64.standard.Encoder;
        const encoded = pane.app.allocator.alloc(u8, encoder.calcSize(content.data.len)) catch @panic("clipboard allocation failed");
        defer pane.app.allocator.free(encoded);
        writer.writer.print("\x1b]52;{c};{s}\x1b\\", .{ destination, encoder.encode(encoded, content.data) }) catch @panic("clipboard encoding failed");
        pane.app.output.append(pane.app.allocator, writer.written()) catch @panic("clipboard output buffer failed");
        request.reply(.{ .success = .{} });
        return;
    }
    if (request.contents.len == 0) {
        writer.writer.print("\x1b]52;{c};\x1b\\", .{destination}) catch @panic("clipboard encoding failed");
        pane.app.output.append(pane.app.allocator, writer.written()) catch @panic("clipboard output buffer failed");
        request.reply(.{ .success = .{} });
    } else request.reply(.unsupported);
}

fn writePty(handler: *Handler, bytes: []const u8) void {
    const pane: *Pane = @alignCast(@fieldParentPtr("term", handler.terminal));
    if (pane.response_error != null) return;
    pane.input.append(pane.app.allocator, bytes) catch |err| {
        pane.response_error = if (err == error.SlowClient) error.TerminalResponseOverflow else err;
    };
}

fn deviceAttributes(_: *Handler) vt.device_attributes.Attributes {
    return .{};
}

fn encodeKey(writer: *std.Io.Writer, key: vaxis.Key, released: bool, term: *vt.Terminal) !void {
    const codepoint = key.codepoint;
    var mapped: vt.input.Key = if (codepoint < 128) vt.input.Key.fromASCII(@intCast(codepoint)) orelse .unidentified else .unidentified;
    inline for (@typeInfo(vt.input.Key).@"enum".field_names) |field| {
        if (@hasDecl(vaxis.Key, field)) {
            if (codepoint == @field(vaxis.Key, field)) mapped = @field(vt.input.Key, field);
        }
        if (comptime std.mem.startsWith(u8, field, "numpad_")) {
            const name = "kp_" ++ field[7..];
            if (@hasDecl(vaxis.Key, name)) {
                if (codepoint == @field(vaxis.Key, name)) mapped = @field(vt.input.Key, field);
            }
        }
    }
    inline for (.{
        .{ "menu", "context_menu" },
        .{ "left_shift", "shift_left" },
        .{ "right_shift", "shift_right" },
        .{ "left_control", "control_left" },
        .{ "right_control", "control_right" },
        .{ "left_alt", "alt_left" },
        .{ "right_alt", "alt_right" },
        .{ "left_super", "meta_left" },
        .{ "right_super", "meta_right" },
        .{ "lower_volume", "audio_volume_down" },
        .{ "raise_volume", "audio_volume_up" },
        .{ "mute_volume", "audio_volume_mute" },
    }) |names| if (codepoint == @field(vaxis.Key, names[0])) {
        mapped = @field(vt.input.Key, names[1]);
    };
    inline for (.{ "left", "right", "up", "down" }) |name| if (codepoint == @field(vaxis.Key, name)) {
        mapped = @field(vt.input.Key, "arrow_" ++ name);
    };
    var buffer: [4]u8 = undefined;
    const text = key.text orelse blk: {
        if ((key.mods.ctrl or key.mods.super) and term.screens.active.kitty_keyboard.current().int() != 0) break :blk "";
        var cp = key.shifted_codepoint orelse codepoint;
        if (cp >= 'a' and cp <= 'z' and key.mods.shift) cp = std.ascii.toUpper(@intCast(cp));
        if (cp < 32 or cp == 127 or (cp >= 57344 and cp <= 63743) or cp > 0x10ffff) break :blk "";
        break :blk buffer[0..try std.unicode.utf8Encode(cp, &buffer)];
    };
    var options = vt.input.KeyEncodeOptions.fromTerminal(term);
    options.macos_option_as_alt = .true;
    try vt.input.encodeKey(writer, .{ .action = if (released) .release else .press, .key = mapped, .mods = .{ .ctrl = key.mods.ctrl, .alt = key.mods.alt, .shift = key.mods.shift, .super = key.mods.super, .caps_lock = key.mods.caps_lock, .num_lock = key.mods.num_lock }, .consumed_mods = .{ .shift = true }, .utf8 = text, .unshifted_codepoint = codepoint }, options);
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, name: []const u8, preferences: @import("settings.zig").Settings, read_only: bool) !void {
    _ = try sys.check(c.prctl(c.PR_SET_CHILD_SUBREAPER, @as(c_ulong, 1), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)), "prctl(pane children)");
    var environment = try environ.createMap(allocator);
    defer environment.deinit();
    var executable: [std.fs.max_path_bytes]u8 = undefined;
    const length = try std.Io.Dir.readLinkAbsolute(io, "/proc/self/exe", &executable);
    const rgb = preferences.focused_border_color;
    var reload_listener = try reload.Listener.init(allocator);
    defer reload_listener.deinit(allocator);
    var app: App = .{ .allocator = allocator, .io = io, .environ = environ, .executable = executable[0..length], .termios = undefined, .size = try sys.Size.get(0), .vx = try vaxis.init(io, allocator, &environment, .{}), .mouse_enabled = preferences.mouse_enabled, .confirm_session_close = preferences.confirm_session_close, .focused_border_color = .{ .rgb = .{ rgb.r, rgb.g, rgb.b } }, .horizontal_gap = preferences.horizontal_gap, .vertical_gap = preferences.vertical_gap, .keys = .{ .bindings = preferences.keybindings, .workspace = true, .report_events = true }, .frame_writer = .init(allocator), .reload_listener = &reload_listener };
    defer {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        app.vx.deinit(allocator, &writer.writer);
        app.output.deinit(allocator);
        app.frame_writer.deinit();
        if (app.status) |text| allocator.free(text);
        if (app.configuration_packet) |packet| allocator.free(packet);
        for (app.panes.items) |pane| pane.deinit();
        app.panes.deinit(allocator);
    }
    app.vx.caps.rgb = true;
    app.initial_read_only = read_only;
    // 使用分号分隔的颜色参数，兼容 VS Code 和 Termux 等终端。
    app.vx.sgr = .legacy;
    _ = try sys.check(c.tcgetattr(0, &app.termios), "tcgetattr(workspace)");
    const signals = try sys.signalFd(&.{ c.SIGWINCH, c.SIGCHLD, c.SIGHUP, c.SIGTERM, c.SIGINT });
    defer sys.close(signals);
    defer sys.unblockSignals() catch @panic("failed to restore workspace signals");
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const initial = try app.create(cwd, .{ .cols = @max(app.size.cols, 12) - 2, .rows = @max(app.size.rows, 5) - 2 }, name, null);
    app.focused = initial;
    app.root = try allocator.create(Node);
    app.root.* = .{ .rect = initial.rect, .content = .{ .pane = initial } };
    defer app.root.deinit(allocator);
    var raw = app.termios;
    c.cfmakeraw(&raw);
    _ = try sys.check(c.tcsetattr(0, c.TCSANOW, &raw), "tcsetattr(workspace)");
    const input_flags = try sys.nonblocking(0, true);
    const output_flags = try sys.nonblocking(1, true);
    defer {
        app.finishDisplay() catch {};
        _ = c.fcntl(0, c.F_SETFL, input_flags);
        _ = c.fcntl(1, c.F_SETFL, output_flags);
        _ = c.tcsetattr(0, c.TCSANOW, &app.termios);
    }
    try app.output.append(allocator, display.reset ++ "\x1b[?1049h\x1b[?2004h\x1b[>4;2m\x1b[>5u");
    app.vx.state.alt_screen = true;
    try app.vx.resize(allocator, &app.frame_writer.writer, .{ .cols = app.size.cols, .rows = app.size.rows, .x_pixel = 0, .y_pixel = 0 });
    try app.output.append(allocator, app.frame_writer.written());
    try app.arrange();
    var fds: std.ArrayList(c.struct_pollfd) = .empty;
    defer fds.deinit(allocator);
    event_loop: while (app.panes.items.len > 0) {
        const before_poll = try sys.monotonicMilliseconds();
        _ = try reload_listener.poll(allocator, 0, 0, before_poll);
        for (app.panes.items, 0..) |pane, index| {
            pane.pollStartup(0, 0, before_poll) catch |err| {
                if (app.panes.items.len == 1 or err == error.OutOfMemory) return err;
                try app.remove(index);
                try app.splitFailure(err);
                continue :event_loop;
            };
        }
        try app.closeRequested();
        if (app.panes.items.len == 0) break;
        if (app.dirty and app.output.pending().len == 0 and before_poll >= app.next_frame) try app.draw();
        fds.clearRetainingCapacity();
        try fds.appendSlice(allocator, &.{ .{ .fd = signals, .events = c.POLLIN, .revents = 0 }, .{ .fd = 0, .events = if (app.focused.input.pending().len < protocol.max_queue - 32768) c.POLLIN else 0, .revents = 0 }, .{ .fd = 1, .events = if (app.output.pending().len > 0) c.POLLOUT else 0, .revents = 0 } });
        for (app.panes.items) |pane| try fds.appendSlice(allocator, &.{
            .{ .fd = pane.fd, .events = (if (app.output.pending().len < protocol.max_queue - 32768) @as(c_short, c.POLLIN) else 0) | (if (pane.starting == null and !pane.options_pending and pane.input.pending().len > 0) @as(c_short, c.POLLOUT) else 0), .revents = 0 },
            .{ .fd = pane.listener, .events = c.POLLIN, .revents = 0 },
            .{ .fd = pane.control orelse -1, .events = @as(c_short, c.POLLIN) | (if (pane.options_pending) @as(c_short, c.POLLOUT) else 0), .revents = 0 },
            .{ .fd = if (pane.closing) |request| request.fd else -1, .events = @as(c_short, c.POLLIN) | (if (pane.closing != null and pane.closing.?.input.pending().len > 0) @as(c_short, c.POLLOUT) else 0), .revents = 0 },
            .{ .fd = if (pane.directory_request) |request| request.fd else -1, .events = @as(c_short, c.POLLIN) | (if (pane.directory_request != null and pane.directory_request.?.output.pending().len > 0) @as(c_short, c.POLLOUT) else 0), .revents = 0 },
            .{ .fd = if (pane.starting) |startup| startup.fd else -1, .events = c.POLLIN, .revents = 0 },
        });
        const reload_index = fds.items.len;
        try fds.appendSlice(allocator, &.{
            .{ .fd = reload_listener.fd, .events = if (reload_listener.request == null) c.POLLIN else 0, .revents = 0 },
            .{ .fd = if (reload_listener.request) |request| request.fd else -1, .events = if (reload_listener.request != null and reload_listener.request.?.reply != null) c.POLLOUT else c.POLLIN, .revents = 0 },
        });
        const now = try sys.monotonicMilliseconds();
        var deadline = app.keys.deadline;
        if (reload_listener.request) |request| deadline = @min(deadline orelse request.deadline, request.deadline);
        if (app.dirty and app.output.pending().len == 0) deadline = @min(deadline orelse app.next_frame, app.next_frame);
        for (app.panes.items) |pane| {
            if (pane.directory_request) |request| deadline = @min(deadline orelse request.deadline, request.deadline);
            if (pane.starting) |startup| deadline = @min(deadline orelse startup.deadline, startup.deadline);
        }
        for (app.panes.items) |pane| if (pane.hold_until) |until| {
            deadline = @min(deadline orelse until, until);
        };
        if (app.selection_drag) |drag| if (drag.pane) |pane| if (pane.selection.deadline) |until| {
            deadline = @min(deadline orelse until, until);
        };
        const timeout: c_int = if (deadline) |value| @intCast(@max(0, value - now)) else -1;
        const count = c.poll(fds.items.ptr, @intCast(fds.items.len), timeout);
        if (count < 0 and c.__errno_location().* == c.EINTR) continue;
        _ = try sys.check(count, "poll(workspace)");
        const after_poll = try sys.monotonicMilliseconds();
        if (app.selection_drag) |drag| if (drag.pane) |pane| if (pane.selection.deadline) |until| {
            if (after_poll >= until) {
                try pane.selection.tick(&pane.term, after_poll);
                pane.render_pending = true;
                app.dirty = true;
            }
        };
        for (app.panes.items) |pane| if (pane.hold_until) |until| {
            if (after_poll >= until) {
                pane.hold_until = null;
                pane.render_pending = true;
                if (app.visible(pane)) app.dirty = true;
            }
        };
        if (fds.items[1].revents & c.POLLIN == 0 or app.confirmation != null) if (app.keys.deadline) |until| if (after_poll >= until) {
            try app.input(app.keys.expire());
        };
        if (count == 0) continue;
        if (fds.items[0].revents & c.POLLIN != 0) {
            var info: c.struct_signalfd_siginfo = undefined;
            while ((try sys.read(signals, std.mem.asBytes(&info))) != null) {
                if (info.ssi_signo == c.SIGWINCH) {
                    app.cancelResize();
                    app.cancelSelection();
                    app.size = try sys.Size.get(0);
                    var writer: std.Io.Writer.Allocating = .init(allocator);
                    defer writer.deinit();
                    try app.vx.resize(allocator, &writer.writer, .{ .cols = app.size.cols, .rows = app.size.rows, .x_pixel = 0, .y_pixel = 0 });
                    try app.output.append(allocator, writer.written());
                    try app.arrange();
                } else if (info.ssi_signo == c.SIGCHLD) {
                    while (true) {
                        var status: c_int = undefined;
                        const pid = c.waitpid(-1, &status, c.WNOHANG);
                        if (pid < 0) switch (c.__errno_location().*) {
                            c.EINTR => continue,
                            c.ECHILD => break,
                            else => return sys.failure("waitpid(workspace children)"),
                        };
                        if (pid == 0) break;
                        for (app.panes.items) |pane| {
                            if (pane.pid != pid) continue;
                            pane.exit_status = status;
                            try @import("server.zig").terminateSession(pane.pid);
                            break;
                        }
                    }
                } else return;
            }
        }
        if (fds.items[2].revents & c.POLLOUT != 0) try app.output.flush(1, false);
        if (fds.items[2].revents & (c.POLLHUP | c.POLLERR) != 0) return;
        if (try reload_listener.poll(allocator, fds.items[reload_index].revents, fds.items[reload_index + 1].revents, after_poll)) try app.reloadConfiguration();
        var removed = false;
        for (app.panes.items, 0..) |pane, index| {
            const events = fds.items[3 + index * 6 ..][0..6];
            pane.pollStartup(events[4].revents, events[5].revents, after_poll) catch |err| {
                if (app.panes.items.len == 1 or err == error.OutOfMemory) return err;
                try app.remove(index);
                try app.splitFailure(err);
                removed = true;
                break;
            };
            if (events[1].revents & c.POLLIN != 0) {
                const fd = try sys.check(c.accept4(pane.listener, null, null, c.SOCK_CLOEXEC | c.SOCK_NONBLOCK), "accept(pane)");
                const peer = try config.peer(fd);
                if (peer.uid != c.getuid()) {
                    sys.close(fd);
                    return error.UnsafePaneClient;
                }
                if (pane.control) |previous| sys.close(previous);
                app.cancelConfirmation(pane);
                pane.control = fd;
                pane.options_pending = false;
            }
            if (events[2].revents & (c.POLLIN | c.POLLHUP) != 0) {
                var buffer: [8192]u8 = undefined;
                if (try sys.read(pane.control.?, &buffer)) |n| {
                    app.cancelConfirmation(pane);
                    if (pane.attached) |state| state.deinit();
                    pane.attached = null;
                    if (n == 0) {
                        sys.close(pane.control.?);
                        pane.control = null;
                        pane.options_pending = false;
                        pane.detaching = false;
                    } else {
                        pane.attached = try std.json.parseFromSlice(context.State, allocator, buffer[0..n], .{ .allocate = .alloc_always });
                        if (app.configuration_packet != null and pane.attached.?.value.reloadable) {
                            pane.attached.?.value.detach = app.keys.bindings.detach;
                            pane.options_pending = true;
                        }
                    }
                    if (app.visible(pane)) app.dirty = true;
                }
            }
            if (pane.control != null and events[2].revents & c.POLLOUT != 0) try pane.flushOptions();
            if (pane.closing) |*request| {
                if (events[3].revents & c.POLLOUT != 0) try request.input.flush(request.fd, true);
                if (events[3].revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) {
                    const alive = try request.reader.receive(allocator, request.fd);
                    var complete = false;
                    while (try request.reader.next()) |reply| {
                        switch (reply.tag) {
                            .ok => {
                                if (reply.payload.len != 0) return error.InvalidMessage;
                                complete = true;
                            },
                            .failure => {
                                if (!std.mem.eql(u8, reply.payload, "SessionNotFound")) return error.SessionCloseFailed;
                                complete = true;
                            },
                            else => return error.InvalidMessage,
                        }
                    }
                    if (complete) {
                        try app.remove(index);
                        removed = true;
                        break;
                    }
                    if (!alive) return error.ConnectionClosed;
                }
            }
            if (!pane.options_pending and events[0].revents & c.POLLOUT != 0) try pane.input.flush(pane.fd, false);
            if (events[0].revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) {
                var buffer: [16384]u8 = undefined;
                if (try sys.readPty(pane.fd, &buffer)) |n| {
                    if (n == 0) {
                        var status: c_int = pane.exit_status orelse 0;
                        app.cancelConfirmation(pane);
                        if (pane.exit_status == null) _ = try sys.check(c.waitpid(pane.pid, &status, 0), "waitpid(pane)");
                        pane.pid = 0;
                        sys.close(pane.fd);
                        pane.fd = -1;
                        if (pane.closing != null) continue;
                        if (pane.close_requested) {
                            try app.remove(index);
                            removed = true;
                            break;
                        }
                        if (app.panes.items.len == 1) {
                            if (pane.initial and status == 0) {
                                // 连接退出时已将原画面移入历史，保留该画面供外层终端显示。
                                pane.term.screens.active.scroll(.{ .delta_row = -@as(isize, pane.term.rows) });
                                pane.render_pending = true;
                            }
                            if (status != 0) return error.RequestFailed;
                            return;
                        }
                        if (pane.initial) {
                            pane.initial = false;
                            if (pane.attached) |state| state.deinit();
                            pane.attached = null;
                            pane.spawn(null, try sys.monotonicMilliseconds() + 2000) catch |err| {
                                if (err == error.OutOfMemory) return err;
                                try app.remove(index);
                                try app.splitFailure(err);
                                removed = true;
                            };
                        } else {
                            try app.remove(index);
                            removed = true;
                        }
                        app.dirty = true;
                        break;
                    }
                    pane.stream.nextSlice(buffer[0..n]);
                    if (pane.response_error) |err| {
                        if (err != error.TerminalResponseOverflow or app.panes.items.len == 1) return err;
                        var message: [96]u8 = undefined;
                        try app.message(try std.fmt.bufPrint(&message, "Pane {d} closed: TerminalResponseOverflow.", .{pane.number}));
                        try app.remove(index);
                        removed = true;
                        break;
                    }
                    pane.render_pending = true;
                    if (pane.stream.handler.semantic_failure) return error.TerminalStateFailure;
                    if (app.visible(pane)) app.dirty = true;
                    if (pane.awaiting_input_output and pane.hold_until == null) {
                        if (pane == app.focused) app.next_frame = 0;
                        pane.awaiting_input_output = false;
                    }
                }
            }
        }
        if (!removed and fds.items[1].revents & (c.POLLIN | c.POLLHUP) != 0) {
            var bytes: [keyboard.Input.read_size]u8 = undefined;
            if (try sys.readPty(0, &bytes)) |n| {
                if (n == 0) return;
                if (app.status) |text| {
                    allocator.free(text);
                    app.status = null;
                    app.repaint = true;
                    app.dirty = true;
                }
                for (bytes[0..n]) |byte| try app.input(try app.keys.feed(&.{byte}, after_poll));
                try app.flushResize();
            }
        }
    }
}
