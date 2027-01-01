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
const persistence = @import("workspace_store.zig");
const switching = @import("workspace_switch.zig");
const view = @import("workspace_view.zig");
const settings = @import("settings.zig");
const pane_session = @import("pane_session.zig");
const DirectoryRequest = pane_session.DirectoryRequest;
const CloseRequest = pane_session.CloseRequest;
const Rect = render.Rect;
const Stream = @TypeOf(@as(*vt.Terminal, undefined).vtStream());
const Handler = @FieldType(Stream, "handler");
const layout = @import("pane_layout.zig");
const Axis = layout.Axis;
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

pub const Start = union(enum) {
    shell: enum { plain, workspace },
    initial: []const u8,
    managed: Managed,
    inactive,

    pub const Managed = struct {
        mode: protocol.WorkspaceAttach.Mode,
        target: []const u8,
        name: []const u8,
        read_only: bool = false,
    };
};

// 不保留解析缓冲区中的切片。分离、退出或重命名时，旧连接的状态随时会释放。
const Binding = struct {
    id: ?[32]u8 = null,
    name: [64]u8 = undefined,
    len: u8 = 0,
    read_only: bool = false,

    pub fn session(self: *const Binding) []const u8 {
        return self.name[0..self.len];
    }

    pub fn set(self: *Binding, name: []const u8, id: ?[]const u8, read_only: bool) !void {
        if (name.len != 0) try config.validateName(name);
        if (id) |value| if (value.len != 32) return error.InvalidSessionIdentity;
        self.id = if (id) |value| value[0..32].* else null;
        @memcpy(self.name[0..name.len], name);
        self.len = @intCast(name.len);
        self.read_only = read_only;
    }
};

pub const Pane = struct {
    app: *App,
    id: usize,
    number: usize,
    pid: c.pid_t = 0,
    exit_status: ?c_int = null,
    pty_eof: bool = false,
    fd: c_int = -1,
    listener: c_int,
    control: ?c_int = null,
    options_pending: bool = false,
    attached: ?std.json.Parsed(context.State) = null,
    address: []u8,
    cwd: []u8,
    initial: bool,
    managed: bool = false,
    parked: bool = false,
    binding: Binding = .{},
    inactive: ?view.Inactive = null,
    written: u64 = 0,
    drain_sent: bool = false,
    rect: Rect,
    term: vt.Terminal,
    stream: Stream,
    state: render.State = .{},
    render_cache: render.Cache = .{},
    render_pending: bool = true,
    reflow_pending: bool = false,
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

    fn needsHistoryReflow(self: *Pane) bool {
        return self.reflow_pending and self.term.cols != self.rect.width - 2 and
            self.term.screens.get(.primary).?.pages.total_rows >= Reflow.min_parallel_rows;
    }

    fn reflow(self: *Pane) !void {
        if (!self.reflow_pending) return;
        try self.stream.handler.resize(.{ .cols = self.rect.width - 2, .rows = self.rect.height - 2 });
        self.reflow_pending = false;
        self.render_pending = true;
    }

    pub fn deinit(self: *Pane) void {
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

    fn spawn(self: *Pane, start: Start, deadline: i64) !void {
        const app = self.app;
        const allocator = app.allocator;
        var environment = try app.environ.createMap(allocator);
        defer environment.deinit();
        _ = environment.swapRemove("IMX_SESSION");
        _ = environment.swapRemove(@import("session_identity.zig").variable);
        _ = environment.swapRemove(context.binding_variable);
        if (start == .shell and start.shell == .workspace) try environment.put(context.binding_variable, "1");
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
        self.initial = start == .initial;
        self.managed = start == .managed;
        self.written = 0;
        const shell = config.env("SHELL") orelse "/bin/sh";
        const executable = try allocator.dupeSentinel(u8, if (start == .shell) shell else app.executable, 0);
        defer allocator.free(executable);
        // 按 ID 连接已有会话时，程序的工作目录由后台保留。连接进程无需进入原启动目录。
        const reconnect = start == .managed;
        const cwd = try allocator.dupeSentinel(u8, if (reconnect) "/" else self.cwd, 0);
        defer allocator.free(cwd);
        const name = try allocator.dupeSentinel(u8, switch (start) {
            .initial => |name| name,
            .managed => |request| request.target,
            .shell => "",
            .inactive => unreachable,
        }, 0);
        defer allocator.free(name);
        const attach_argv = [_:null]?[*:0]const u8{ executable, if (app.initial_read_only) "read" else "attach", "--", name };
        const managed_argv = [_:null]?[*:0]const u8{ executable, "__workspace", if (start == .managed) @tagName(start.managed.mode) else null, if (name.len > 0) name else null };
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
            const argv: [*:null]const ?[*:0]const u8 = switch (start) {
                .initial => &attach_argv,
                .shell => &shell_argv,
                .managed => &managed_argv,
                .inactive => unreachable,
            };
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

    fn childExited(self: *Pane, status: c_int) !void {
        try @import("server.zig").terminateSession(self.pid);
        self.pid = 0;
        self.exit_status = status;
    }

    fn endOfStream(self: *Pane) void {
        self.app.cancelConfirmation(self);
        // 提前关闭主端会给仍在退出的前台进程发送 SIGHUP。保留描述符，停止轮询。
        self.pty_eof = true;
        self.input.clear();
    }

    fn directory(self: *Pane) ![]u8 {
        const app = self.app;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        return app.allocator.dupe(u8, try sys.processDirectory(app.io, self.pid, &buffer));
    }

    fn pollStartup(self: *Pane, query_events: c_short, startup_events: c_short, now: i64) !void {
        const allocator = self.app.allocator;
        if (self.directory_request) |*request| {
            if (try request.poll(allocator, self.app.io, query_events, now)) |path| {
                var transferred = false;
                defer if (!transferred) allocator.free(path);
                if (self.directory_source) |id| for (self.app.panes.items) |source| {
                    if (source.id != id) continue;
                    if (source.attached) |state| if (std.mem.eql(u8, state.value.session, request.query.name)) {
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
                return self.spawn(self.app.newShell(), deadline);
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

    pub fn flushInput(self: *Pane) !void {
        const before = self.input.pending().len;
        try self.input.flush(self.fd, false);
        self.written +%= before - self.input.pending().len;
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

// 长历史的宽度变化需要逐行重排。各个终端独立处理，全部完成后再读取程序输出。
const Reflow = struct {
    const max_parallel = 4;
    const min_parallel_rows = 256;

    result: vt.Terminal.ResizeError!void,

    fn run(self: *Reflow, pane: *Pane) void {
        self.result = pane.reflow();
    }

    fn batch(panes: []const *Pane) !void {
        // Linux 对匿名映射同时检查地址空间和数据段上限。存在上限时逐个重排并释放闲置页面。
        if ((try std.posix.getrlimit(.AS)).cur != std.posix.RLIM.INFINITY or
            (try std.posix.getrlimit(.DATA)).cur != std.posix.RLIM.INFINITY)
        {
            for (panes) |pane| {
                try pane.reflow();
                terminal.releaseUnusedPages(pane.term.screens.get(.primary).?);
            }
            return;
        }
        if (panes.len == 1) return panes[0].reflow();
        // 每批按可用资源安排并行度，无法分配工作线程的任务由当前线程直接执行。
        var pool = std.Io.Threaded.init(panes[0].app.allocator, .{
            .stack_size = 1024 * 1024,
            .async_limit = .limited(max_parallel - 1),
        });
        defer pool.deinit();
        const io = pool.io();
        var group: std.Io.Group = .init;
        var jobs: [max_parallel]Reflow = undefined;
        for (panes[1..], 1..) |pane, i| group.async(io, Reflow.run, .{ &jobs[i], pane });
        jobs[0].run(panes[0]);
        try group.await(io);
        for (jobs[0..panes.len]) |job| try job.result;
    }
};

pub const App = struct {
    const frame_ms = 16;

    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    executable: []const u8,
    termios: c.struct_termios,
    size: sys.Size,
    panes: std.ArrayList(*Pane) = .empty,
    next_id: usize = 1,
    geometry: layout.Layout = undefined,
    focused: *Pane = undefined,
    mouse_pane: ?*Pane = null,
    mouse_enabled: bool,
    confirm_session_close: bool,
    mouse_mode: MouseMode = .none,
    resize_drag: ?struct { capture: ?layout.Drag, pending: ?layout.Point = null, preview: ?layout.Drop = null } = null,
    move_label: [80]u8 = undefined,
    reflow_at: ?i64 = null,
    separator_click: ?struct { x: i32, y: i32, time: i64, repeated: bool } = null,
    selection_drag: ?struct { pane: ?*Pane } = null,
    zoomed: bool = false,
    dirty: bool = false,
    repaint: bool = true,
    next_frame: i64 = 0,
    frame_writer: std.Io.Writer.Allocating,
    offset: [2]u16 = .{ 0, 0 },
    vx: vaxis.Vaxis,
    focused_border_color: vaxis.Color,
    move_preview: @import("settings.zig").MovePreview,
    output: protocol.Queue = .{ .limit = protocol.max_output },
    keys: keyboard.Input,
    keyboard_flags: u5 = 5,
    status: ?[]u8 = null,
    confirmation: ?struct { pane: *Pane, request: CloseRequest } = null,
    prompt_buffer: [160]u8 = undefined,
    initial_read_only: bool = false,
    reload_listener: *reload.Listener,
    configuration_packet: ?[]u8 = null,
    store: ?*persistence.Store = null,
    parked: std.ArrayList(switching.Parked) = .empty,
    workspace_options: settings.Workspace,
    picker: ?view.Picker = null,
    save_at: ?i64 = null,
    leaving: bool = false,
    retiring: std.ArrayList(*Pane) = .empty,

    pub fn readOnly(self: *const App) bool {
        return if (self.store) |store| store.read_only else false;
    }

    const save_immediately = 0;
    const debounce_save = -1;

    pub fn scheduleSave(self: *App) void {
        if (self.store != null and !self.readOnly()) self.save_at = save_immediately;
    }

    fn debounceSave(self: *App) void {
        if (self.store != null and !self.readOnly() and self.save_at != save_immediately)
            self.save_at = debounce_save;
    }

    fn autosave(self: *App, now: i64) !void {
        if (self.resize_drag != null and self.resize_drag.?.capture != null) return;
        const until = self.save_at orelse return;
        if (until == debounce_save) {
            self.save_at = now + 40;
        } else if (now >= until) {
            switching.save(self) catch |err| {
                self.save_at = null;
                try self.workspaceError(err);
            };
        }
    }

    pub fn workspaceError(self: *App, err: anyerror) !void {
        if (err == error.OutOfMemory) return err;
        var buffer: [160]u8 = undefined;
        return self.message(try std.fmt.bufPrint(&buffer, "Workspace: {s}", .{@errorName(err)}));
    }

    fn paneGroup(self: *App, index: usize) []*Pane {
        return if (index == 0) self.panes.items else self.parked.items[index - 1].panes.items;
    }

    pub fn reloadConfiguration(self: *App) !void {
        var diagnostics: std.Io.Writer.Allocating = .init(self.allocator);
        defer diagnostics.deinit();
        var preferences = @import("settings.zig").load(self.allocator, self.io, .{ .required = true, .diagnostics = &diagnostics.writer }) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (err != error.RequestFailed) try diagnostics.writer.print("imx: {s}\n", .{@errorName(err)});
            return self.reload_listener.respond(self.allocator, diagnostics.written());
        };
        defer preferences.deinit(self.allocator);
        for (0..self.parked.items.len + 1) |i| for (self.paneGroup(i)) |pane| if (pane.attached) |state| {
            if (!state.value.reloadable) return self.reload_listener.respond(self.allocator, "imx: ReloadUnsupportedByClient\n");
        };
        const gaps = [2]u16{ preferences.horizontal_gap, preferences.vertical_gap };
        const gaps_changed = !std.meta.eql(self.geometry.gap, gaps);
        self.cancelResize();
        if (gaps_changed) self.geometry.fit(self.size, gaps) catch {
            return self.reload_listener.respond(self.allocator, "imx: Pane gaps exceed the supported layout size (ReloadLayoutTooLarge).\n");
        };
        const packet = try std.json.Stringify.valueAlloc(self.allocator, context.Options{ .keybindings = preferences.keybindings, .mouse_enabled = preferences.mouse_enabled }, .{});
        if (self.configuration_packet) |previous| self.allocator.free(previous);
        self.configuration_packet = packet;
        self.cancelSelection();
        self.mouse_pane = null;
        self.keys.bindings = preferences.keybindings;
        self.mouse_enabled = preferences.mouse_enabled;
        self.confirm_session_close = preferences.confirm_session_close;
        if (!self.confirm_session_close) self.cancelConfirmation(self.focused);
        const rgb = preferences.focused_border_color;
        self.focused_border_color = .{ .rgb = .{ rgb.r, rgb.g, rgb.b } };
        self.move_preview = preferences.move_preview;
        self.workspace_options = preferences.workspace;
        for (0..self.parked.items.len + 1) |i| for (self.paneGroup(i)) |pane| if (pane.attached) |*state| {
            state.value.detach = preferences.keybindings.detach;
            pane.options_pending = true;
        };
        if (gaps_changed) try self.arrange();
        self.dirty = true;
        self.repaint = true;
        return self.reload_listener.respond(self.allocator, "ok");
    }

    fn visible(self: *const App, pane: *const Pane) bool {
        return !pane.parked and (!self.zoomed or pane == self.focused);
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

    pub fn newShell(self: *App) Start {
        return .{ .shell = if (self.store != null) .workspace else .plain };
    }

    fn create(self: *App, cwd: []const u8, size: sys.Size, start: Start, request: ?DirectoryRequest) !*Pane {
        try self.panes.ensureUnusedCapacity(self.allocator, 1);
        const pane = try self.allocatePane(cwd, size, start, request);
        pane.number = self.availableNumber();
        self.panes.appendAssumeCapacity(pane);
        return pane;
    }

    pub fn allocatePane(self: *App, cwd: []const u8, size: sys.Size, start: Start, request: ?DirectoryRequest) !*Pane {
        const pane = try self.allocator.create(Pane);
        errdefer self.allocator.destroy(pane);
        const address = try std.fmt.allocPrint(self.allocator, "imx-{d}-{d}", .{ c.getpid(), self.next_id });
        errdefer self.allocator.free(address);
        const path = try self.allocator.dupe(u8, cwd);
        errdefer self.allocator.free(path);
        const listener = try context.listen(address);
        errdefer sys.close(listener);
        pane.* = .{ .app = self, .id = self.next_id, .number = 0, .listener = listener, .address = address, .cwd = path, .initial = false, .rect = .{ .width = size.cols, .height = size.rows }, .term = try terminal.init(self.allocator, self.io, size), .stream = undefined };
        pane.stream = pane.term.vtStream();
        errdefer {
            pane.stream.deinit();
            pane.term.deinit(self.allocator);
        }
        enableEffects(pane);
        // 恢复和选择器都已确认目标 ID。连接尚未完成或启动失败时也要保存原会话。
        if (start == .managed) {
            const target = start.managed;
            try pane.binding.set(target.name, target.target, target.read_only);
        }
        if (request == null and start != .inactive) try pane.spawn(start, try sys.monotonicMilliseconds() + 2000);
        pane.directory_request = request;
        self.next_id += 1;
        return pane;
    }

    pub fn focusedIndex(self: *const App) usize {
        return std.mem.indexOfScalar(*Pane, self.panes.items, self.focused).?;
    }

    pub fn arrange(self: *App) !void {
        try self.applyLayout(false);
    }

    fn applyLayout(self: *App, dragging: bool) !void {
        var changed = false;
        var pending = false;
        for (self.panes.items, 0..) |pane, i| {
            const old = pane.rect;
            pane.rect = if (self.zoomed and pane == self.focused)
                .{ .width = @max(self.size.cols, layout.minimum[0]), .height = @max(self.size.rows, layout.minimum[1]) }
            else
                self.geometry.rect(i);
            if (!self.visible(pane)) continue;
            if (!std.meta.eql(old, pane.rect)) changed = true;
            const size: sys.Size = .{ .cols = pane.rect.width - 2, .rows = pane.rect.height - 2 };
            const reflow = pane.term.cols != size.cols or pane.term.rows != size.rows;
            const resized = if (pane.reflow_pending) old.width != pane.rect.width or old.height != pane.rect.height else reflow;
            if (resized and pane.fd >= 0 and !pane.pty_eof) try size.set(pane.fd);
            // 拖动时立即通知程序。新输出到达前，连续的尺寸变化只需重排一次历史。
            pane.reflow_pending = reflow;
            if (pane.fd < 0) try pane.reflow();
            pending = pending or pane.reflow_pending;
        }
        if (dragging and !changed) return;
        self.reflow_at = if (pending) self.reflow_at orelse try sys.monotonicMilliseconds() + frame_ms else null;
        if (!dragging) try self.finishReflow();
        self.updateOffset();
        self.dirty = true;
        if (!dragging) self.repaint = true;
        self.next_frame = 0;
    }

    pub fn finishReflow(self: *App) !void {
        if (self.reflow_at == null) return;
        var batch: [Reflow.max_parallel]*Pane = undefined;
        var count: usize = 0;
        for (self.panes.items) |pane| {
            if (!pane.reflow_pending) continue;
            // 短历史和高度变化的处理成本较低。结束同步输出会通知工作区，必须在事件线程处理。
            if (!pane.needsHistoryReflow() or pane.term.modes.get(.synchronized_output)) {
                try pane.reflow();
                continue;
            }
            batch[count] = pane;
            count += 1;
            if (count == batch.len) {
                try Reflow.batch(&batch);
                count = 0;
            }
        }
        if (count > 0) try Reflow.batch(batch[0..count]);
        self.reflow_at = null;
        self.dirty = true;
    }

    fn updateOffset(self: *App) void {
        const previous = self.offset;
        const canvas = if (self.zoomed) self.focused.rect else self.geometry.canvas();
        const active = self.focused.rect;
        const dragging = if (self.resize_drag) |drag| drag.capture != null else false;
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
        try self.setFocus(pane);
        self.updateOffset();
    }

    fn setFocus(self: *App, pane: *Pane) !void {
        if (self.focused == pane) return;
        if (!self.mouse_enabled) self.mouse_pane = null;
        if (self.focused.term.modes.get(.focus_event)) try self.focused.input.append(self.allocator, "\x1b[O");
        self.focused = pane;
        self.debounceSave();
        if (pane.term.modes.get(.focus_event)) try pane.input.append(self.allocator, "\x1b[I");
        self.dirty = true;
        self.next_frame = 0;
    }

    fn focusDirection(self: *App, direction: Direction) !void {
        const active = self.geometry.rect(self.focusedIndex());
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
            const order = std.mem.order(u32, &score, &best);
            if (order == .lt or (order == .eq and (if (horizontal) rect.y < target.?.rect.y else rect.x < target.?.rect.x))) {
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
        if (self.readOnly()) return;
        if (self.focused.close_requested) return;
        try self.setZoom(false);
        const horizontal = direction == .left or direction == .right;
        const edge = if (resize == .grow) direction else direction.opposite();
        self.cancelResize();
        self.cancelSelection();
        const axis: Axis = if (horizontal) .right else .down;
        const step: i32 = if (direction == .left or direction == .up) -1 else 1;
        if (self.geometry.resize(self.focusedIndex(), axis, edge == .left or edge == .up, step)) {
            self.debounceSave();
            try self.arrange();
        }
    }

    fn remove(self: *App, index: usize) !void {
        self.cancelResize();
        self.cancelSelection();
        const pane = self.panes.items[index];
        self.cancelConfirmation(pane);
        self.geometry.remove(index);
        self.scheduleSave();
        _ = self.panes.orderedRemove(index);
        if (pane == self.focused or self.panes.items.len < 2) self.zoomed = false;
        if (self.mouse_pane == pane) self.mouse_pane = null;
        if (self.panes.items.len > 0 and self.focused == pane) self.focused = self.panes.items[@min(index, self.panes.items.len - 1)];
        pane.deinit();
        if (self.panes.items.len > 0) {
            try self.geometry.fit(self.size, self.geometry.gap);
            try self.arrange();
        }
    }

    // PTY EOF 和 SIGCHLD 的顺序不固定。读完尾部输出并取得退出状态后才回收窗格。
    fn finishPane(self: *App, index: usize) !bool {
        const pane = self.panes.items[index];
        const status = pane.exit_status.?;
        std.debug.assert(pane.pty_eof and pane.closing == null);
        if (pane.close_requested or (self.store != null and !pane.managed)) {
            try self.remove(index);
            return self.panes.items.len != 0;
        }
        if (self.store != null) return switching.finishManaged(self, pane, status);
        if (self.panes.items.len == 1) {
            if (status != 0) return error.RequestFailed;
            if (pane.initial) {
                // 连接已将原画面移入历史，保留它供外层终端显示。
                pane.term.screens.active.scroll(.{ .delta_row = -@as(isize, pane.term.rows) });
                pane.render_pending = true;
            }
            return false;
        }
        if (!pane.initial) {
            try self.remove(index);
            return true;
        }
        sys.close(pane.fd);
        pane.fd = -1;
        pane.pty_eof = false;
        pane.initial = false;
        if (pane.attached) |state| state.deinit();
        pane.attached = null;
        if (pane.control) |fd| sys.close(fd);
        pane.control = null;
        pane.options_pending = false;
        pane.detaching = false;
        pane.spawn(self.newShell(), try sys.monotonicMilliseconds() + 2000) catch |err| {
            if (err == error.OutOfMemory) return err;
            try self.remove(index);
            try self.splitFailure(err);
        };
        self.dirty = true;
        return true;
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
                    const prepared = CloseRequest.init(self.allocator, self.io, state.value) catch |err| {
                        try self.closeFailure(pane, err);
                        continue;
                    };
                    if (prepared) |request| {
                        if (!self.confirm_session_close) {
                            pane.closing = request;
                            try pane.closing.?.start();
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
            } else if ((pane.initial or pane.managed) and pane.inactive == null and pane.exit_status == null) continue;
            try self.remove(index);
            break;
        }
    }

    fn closeFailure(self: *App, pane: *Pane, err: anyerror) !void {
        if (err == error.OutOfMemory) return err;
        if (pane.closing) |*request| request.deinit(self.allocator);
        pane.closing = null;
        pane.close_requested = false;
        var buffer: [160]u8 = undefined;
        try self.message(try std.fmt.bufPrint(&buffer, "Cannot confirm session termination in pane {d}: {s}.", .{ pane.number, @errorName(err) }));
    }

    fn cancelConfirmation(self: *App, pane: *Pane) void {
        if (self.confirmation == null or self.confirmation.?.pane != pane) return;
        self.confirmation.?.request.deinit(self.allocator);
        self.confirmation = null;
        pane.close_requested = false;
        self.dirty = true;
        self.repaint = true;
    }

    pub fn split(self: *App, axis: Axis, existing: ?Start.Managed) !void {
        if (self.readOnly()) return self.message("Read-only workspace. Use the workspace picker to take over.");
        const selected = self.focused;
        if (selected.directory_request != null or selected.starting != null) return self.message("This pane is still starting.");
        try self.setZoom(false);
        const rect = selected.rect;
        const index = self.focusedIndex();
        if (rect.width > self.size.cols or rect.height > self.size.rows or !self.geometry.canSplit(index, axis)) {
            try self.message("Not enough space to split this pane.");
            return;
        }
        var request: ?DirectoryRequest = null;
        defer if (request) |*pending| pending.deinit(self.allocator);
        if (existing == null and selected.inactive == null) if (selected.attached) |state| {
            request = DirectoryRequest.init(self.allocator, self.io, state.value) catch |err| return self.splitFailure(err);
        } else {
            const path = selected.directory() catch |err| return self.splitFailure(err);
            self.allocator.free(selected.cwd);
            selected.cwd = path;
        };
        const start: Start = if (existing) |target| .{ .managed = target } else self.newShell();
        const pane = self.create(selected.cwd, .{ .cols = rect.width - 2, .rows = rect.height - 2 }, start, request) catch |err| return self.splitFailure(err);
        request = null;
        pane.directory_source = selected.id;
        self.cancelResize();
        self.cancelSelection();
        try self.geometry.split(self.allocator, index, axis);
        try self.arrange();
        try self.focus(pane);
        self.scheduleSave();
    }

    fn splitFailure(self: *App, err: anyerror) !void {
        if (err == error.OutOfMemory) return err;
        var buffer: [160]u8 = undefined;
        try self.message(try std.fmt.bufPrint(&buffer, "Cannot start pane: {s}.", .{@errorName(err)}));
    }

    fn message(self: *App, text: []const u8) !void {
        const copy = try self.allocator.dupe(u8, text);
        if (self.status) |value| self.allocator.free(value);
        self.status = copy;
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
        if (self.picker) |*picker| {
            try picker.draw(&self.vx.screen, self.focused_border_color);
            return self.writeFrame();
        }
        if (self.repaint) {
            self.vx.screen.clear();
        } else {
            for (self.panes.items) |pane| {
                if (self.visible(pane)) pane.render_cache.clearMoved(&self.vx.screen, pane.rect, self.offset);
            }
        }
        const moving = if (self.confirmation == null) self.movingPane() else null;
        const preview = if (moving != null) self.resize_drag.?.preview else null;
        for (self.panes.items, 0..) |pane, index| {
            if (!self.visible(pane)) continue;
            var title_buffer: [128]u8 = undefined;
            const name = if (pane.inactive) |reason|
                if (reason == .local_shell) "shell" else pane.binding.session()
            else if (pane.attached) |state|
                state.value.session
            else if (pane.directory_request != null or pane.starting != null or pane.managed) "starting" else "shell";
            const read = self.readOnly() or (self.store != null and pane.attached != null and pane.attached.?.value.read_only);
            const title = try std.fmt.bufPrint(&title_buffer, " {d}: {s}{s}{s} ", .{ pane.number, name, if (self.zoomed) " [zoom]" else "", if (read) " [read]" else "" });
            if (pane.hold_until == null and pane.render_pending) {
                try pane.state.update(self.allocator, &pane.term);
                pane.render_pending = false;
            }
            pane.render_cache.setTint(self.previewTint(preview, index));
            try render.draw(self.allocator, &pane.render_cache, &self.vx.screen, &pane.term, &pane.state, pane.rect, self.offset, pane == self.focused, self.zoomed, self.focused_border_color, title, self.repaint);
            if (pane.inactive) |reason| view.placeholder(&self.vx.screen, pane.rect, self.offset, reason, pane == self.focused, self.readOnly());
        }
        if (self.store) |store| {
            const canvas = if (self.zoomed) self.focused.rect else self.geometry.canvas();
            if (self.size.rows + self.offset[1] == canvas.height)
                view.label(&self.vx.screen, store.name, self.workspace_options);
        }
        if (self.confirmation) |confirmation| {
            try self.drawConfirmation(confirmation.pane);
        } else if (moving) |source| {
            try self.drawMove(source, preview);
        } else if (self.status) |text| for (text[0..@min(text.len, self.size.cols)], 0..) |_, col| self.vx.screen.writeCell(@intCast(col), self.size.rows - 1, .{ .char = .{ .grapheme = text[col..][0..1] }, .style = .{ .fg = .{ .index = 0 }, .bg = .{ .index = 3 } } });
        try self.writeFrame();
    }

    fn writeFrame(self: *App) !void {
        self.frame_writer.clearRetainingCapacity();
        try self.vx.render(&self.frame_writer.writer);
        try self.output.append(self.allocator, self.frame_writer.written());
        self.dirty = false;
        self.repaint = false;
        self.next_frame = try sys.monotonicMilliseconds() + frame_ms;
    }

    fn movingPane(self: *App) ?*Pane {
        const drag = self.resize_drag orelse return null;
        const capture = drag.capture orelse return null;
        return if (capture.kind == .corner) self.panes.items[capture.source.?] else null;
    }

    fn previewTint(self: *const App, preview: ?layout.Drop, index: usize) ?render.Tint {
        const drop = preview orelse return null;
        if (drop.target != index or self.move_preview.opacity == 0) return null;
        return .{
            .area = drop.previewArea(self.panes.items[index].rect) orelse return null,
            .rgb = self.move_preview.target_color,
            .opacity = self.move_preview.opacity,
        };
    }

    fn drawMove(self: *App, source: *Pane, preview: ?layout.Drop) !void {
        const screen = &self.vx.screen;
        const colors = self.move_preview;
        const drop = preview orelse return render.drawMove(&source.render_cache, screen, source.rect, self.offset, colors.source_color, " MOVE   Drag to another pane ", " MOVE ");
        const target = self.panes.items[drop.target];
        const source_label = if (drop.action == .swap)
            try std.fmt.bufPrint(&self.move_label, " MOVE  {d} ↔ {d} ", .{ source.number, target.number })
        else
            try std.fmt.bufPrint(&self.move_label, " MOVE  {d} ", .{source.number});
        const label: [2][]const u8 = switch (drop.action) {
            .swap => .{ " ↔ Swap ", " ↔ " },
            .left => .{ " ← Move left ", " ← Left " },
            .right => .{ " → Move right ", " → Right " },
            .above => .{ " ↑ Move above ", " ↑ Above " },
            .below => .{ " ↓ Move below ", " ↓ Below " },
            .blocked => .{ " NO ROOM ", " NO ROOM " },
        };
        const accent = if (drop.action == .blocked) colors.blocked_color else colors.target_color;
        try render.drawMove(&source.render_cache, screen, source.rect, self.offset, colors.source_color, source_label, " MOVE ");
        try render.drawMove(&target.render_cache, screen, target.rect, self.offset, accent, label[0], label[1]);
    }

    fn drawConfirmation(self: *App, pane: *Pane) !void {
        const rgb = self.focused_border_color.rgb;
        const style = render.badgeStyle(.{ .r = rgb[0], .g = rgb[1], .b = rgb[2] });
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

    pub fn showDrainPrompt(self: *App) !void {
        try display.writeControl(unfinishedCharacter(self.output.pending()));
        self.output.clear();
        // 等待退出时直接读取 Ctrl+C 字节，先关闭 Kitty 键盘协议和 xterm modifyOtherKeys。
        try display.writeControl("\x18\x1b\\\x1b[?2026l" ++ display.reset_keyboard ++ "\x1b[>4;0m\x1b[0m\r\nSending pending input. Ctrl+C to discard and exit.");
    }

    fn finishDisplay(self: *App) !void {
        defer {
            // 关闭最后一个窗格或最终重绘超时，也可能停在一个多字节字符中间。
            display.writeControl(unfinishedCharacter(self.output.pending())) catch {};
            display.restore() catch {};
        }
        if (self.panes.items.len == 0) return;
        self.cancelResize();
        self.cancelConfirmation(self.focused);
        self.frame_writer.clearRetainingCapacity();
        try self.frame_writer.writer.writeAll(unfinishedCharacter(self.output.pending()));
        try display.finish(&self.frame_writer.writer, self.size);
        self.output.clear();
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

    fn readInput(self: *App, now: i64) !bool {
        var bytes: [keyboard.Input.read_size]u8 = undefined;
        // 合并积压的拖动坐标。限制单轮读取量和耗时，让持续输出的程序也能及时刷新。
        const max_reads = 128 * 1024 / keyboard.Input.read_size;
        const deadline = now + frame_ms / 4;
        for (0..max_reads) |_| {
            const n = try sys.readPty(0, &bytes) orelse break;
            if (n == 0) return false;
            if (self.status) |text| {
                self.allocator.free(text);
                self.status = null;
                self.repaint = true;
                self.dirty = true;
            }
            var remaining: []const u8 = bytes[0..n];
            while (remaining.len > 0) try self.input(try self.keys.nextEvent(&remaining, now));
            const drag = self.resize_drag orelse break;
            if (drag.pending == null or self.focused.input.pending().len >= input_high_water or
                try sys.monotonicMilliseconds() >= deadline) break;
        }
        try self.flushResize();
        return true;
    }

    fn input(self: *App, result: keyboard.Input.Result) !void {
        if (result.event == null and result.action == null and result.bytes.len == 0) return;
        if (result.event) |event| switch (event) {
            .mouse => |mouse| if (self.mouse_enabled and self.confirmation == null and try self.continueResize(mouse)) return,
            // 拖动角落期间忽略 Esc 的按下、重复和松开，防止触发关闭窗格等快捷键。
            .key_press, .key_release => |key| if (key.matchExact(vaxis.Key.escape, .{}) and self.movingPane() != null) return,
            else => {},
        };
        try self.flushResize();
        try self.finishReflow();
        if (self.leaving) return;
        if (self.picker != null) {
            if (result.event) |event| switching.pick(self, event) catch |err| try self.workspaceError(err);
            return;
        }
        if (self.confirmation == null) {
            if (result.action) |action| switch (action) {
                .workspace_select => return switching.showPicker(self, .workspaces) catch |err| self.workspaceError(err),
                .workspace_previous, .workspace_next => return switching.cycle(self, action == .workspace_next) catch |err| self.workspaceError(err),
                else => {},
            };
            if (self.store != null and self.panes.items.len == 1 and self.focused.attached == null and
                (self.focused.inactive != null or !self.focused.managed))
            {
                if (result.event) |event| if (event == .key_press and self.keys.bindings.detach.matches(event.key_press, result.bytes)) {
                    self.leaving = true;
                    return;
                };
            }
            if (self.focused.inactive != null and result.action == null) {
                const event = result.event orelse return;
                if (event == .key_press) {
                    return switching.inactiveInput(self, event.key_press) catch |err| self.workspaceError(err);
                }
                if (event != .mouse) return;
            }
        }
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
                try confirmation.request.start();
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
                .split_right => try self.split(.right, null),
                .split_down => try self.split(.down, null),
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
        if (pane.close_requested or pane.pty_eof) return;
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
                try keyboard.encodeKey(&writer.writer, key, event == .key_release, &pane.term);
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

    pub fn cancelResize(self: *App) void {
        self.separator_click = null;
        if (self.resize_drag) |*drag| {
            const capture = drag.capture orelse return;
            if (capture.kind == .corner) {
                self.dirty = true;
                self.next_frame = 0;
            } else {
                self.geometry.rememberChanges();
                self.scheduleSave();
            }
            drag.capture = null;
            drag.pending = null;
            self.updateOffset();
        }
    }

    fn flushResize(self: *App) !void {
        const drag = if (self.resize_drag) |*value| value else return;
        const position = drag.pending orelse return;
        drag.pending = null;
        const capture = drag.capture orelse return;
        if (capture.kind == .corner) {
            const preview = self.geometry.dropAt(capture.source.?, position);
            if (std.meta.eql(drag.preview, preview)) return;
            drag.preview = preview;
            self.dirty = true;
            self.next_frame = 0;
            return;
        }
        self.geometry.dragTo(capture, position);
        try self.applyLayout(true);
    }

    fn continueResize(self: *App, mouse: vaxis.Mouse) !bool {
        const drag = if (self.resize_drag) |*value| value else return false;
        const released = mouse.type == .release and (mouse.button == .left or mouse.button == .none);
        if (!released and (mouse.type != .drag or mouse.button != .left)) return false;
        const x: i32 = @as(i32, mouse.col) + self.offset[0];
        const y: i32 = @as(i32, mouse.row) + self.offset[1];
        if (self.separator_click) |click| {
            if (x != click.x or y != click.y) self.separator_click = null;
        }
        if (!released) {
            if (drag.capture != null) drag.pending = .{ x, y };
            return true;
        }
        if (drag.capture) |capture| {
            if (self.separator_click != null and self.separator_click.?.repeated) {
                self.geometry.center(capture);
                self.separator_click = null;
            } else self.geometry.dragTo(capture, .{ x, y });
            self.geometry.rememberChanges();
            self.scheduleSave();
        }
        self.resize_drag = null;
        try self.arrange();
        return true;
    }

    pub fn cancelSelection(self: *App) void {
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
            self.cancelResize();
            self.resize_drag = null;
            self.cancelSelection();
            self.selection_drag = null;
            if (!self.zoomed and !self.readOnly()) if (self.geometry.beginDrag(.{ x, y }, mouse.mods.alt)) |capture| {
                // 鼠标按下和松开使用同一视口，结束拖动后再滚动到新焦点。
                if (capture.kind == .separator) {
                    const now = try sys.monotonicMilliseconds();
                    const repeated = if (previous) |click|
                        @abs(x - click.x) + @abs(y - click.y) <= 1 and now - click.time <= 400
                    else
                        false;
                    self.separator_click = .{ .x = x, .y = y, .time = now, .repeated = repeated };
                } else {
                    try self.setFocus(self.panes.items[capture.source.?]);
                    if (capture.kind == .corner) self.dirty = true;
                }
                self.mouse_pane = null;
                self.resize_drag = .{ .capture = capture };
                return;
            };
        }
        if (self.resize_drag != null) return;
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
            if (pane.inactive != null) return;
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

// PTY 的短写可能切断边框或内容中的 UTF-8 字符。丢弃旧帧前只需补齐开头的续字节。
fn unfinishedCharacter(pending: []const u8) []const u8 {
    var n: usize = 0;
    while (n < @min(pending.len, 3) and pending[n] & 0xc0 == 0x80) n += 1;
    return pending[0..n];
}

test "discarding a partially written terminal frame never truncates a character" {
    const frame = "aé│文🦎\x1b[0m";
    for (0..frame.len + 1) |written| {
        const rest = unfinishedCharacter(frame[written..]);
        try std.testing.expect(std.unicode.utf8ValidateSlice(frame[0 .. written + rest.len]));
        try std.testing.expect(rest.len <= 3);
        if (std.unicode.utf8ValidateSlice(frame[0..written])) try std.testing.expectEqual(0, rest.len);
    }
}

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

pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, session: ?[]const u8, preferences: @import("settings.zig").Settings, read_only: bool) !void {
    return runInterface(allocator, io, environ, session, preferences, read_only, null, false);
}

pub fn runNamed(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, name: []const u8, preferences: settings.Settings, force: bool) !void {
    return runInterface(allocator, io, environ, null, preferences, false, name, force);
}

fn runInterface(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, session: ?[]const u8, preferences: settings.Settings, read_only: bool, name: ?[]const u8, force: bool) !void {
    _ = try sys.check(c.prctl(c.PR_SET_CHILD_SUBREAPER, @as(c_ulong, 1), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)), "prctl(pane children)");
    var environment = try environ.createMap(allocator);
    defer environment.deinit();
    var executable: [std.fs.max_path_bytes]u8 = undefined;
    const length = try std.Io.Dir.readLinkAbsolute(io, "/proc/self/exe", &executable);
    const rgb = preferences.focused_border_color;
    var reload_listener = try reload.Listener.init(allocator);
    defer reload_listener.deinit(allocator);
    var app: App = .{
        .workspace_options = preferences.workspace,
        .allocator = allocator,
        .io = io,
        .environ = environ,
        .executable = executable[0..length],
        .termios = try sys.RawTerminal.attributes(),
        .size = try sys.Size.get(0),
        .vx = try vaxis.init(io, allocator, &environment, .{}),
        .mouse_enabled = preferences.mouse_enabled,
        .confirm_session_close = preferences.confirm_session_close,
        .focused_border_color = .{ .rgb = .{ rgb.r, rgb.g, rgb.b } },
        .move_preview = preferences.move_preview,
        .keys = .{ .bindings = preferences.keybindings, .workspace = true, .report_events = true },
        .frame_writer = .init(allocator),
        .reload_listener = &reload_listener,
    };
    defer {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        app.vx.deinit(allocator, &writer.writer);
        app.output.deinit(allocator);
        app.frame_writer.deinit();
        if (app.confirmation) |*confirmation| confirmation.request.deinit(allocator);
        if (app.status) |text| allocator.free(text);
        if (app.configuration_packet) |packet| allocator.free(packet);
        for (app.parked.items) |*group| group.deinit(allocator);
        app.parked.deinit(allocator);
        if (app.picker) |*picker| picker.deinit();
        if (app.store) |store| store.deinit();
        for (app.retiring.items) |pane| pane.deinit();
        app.retiring.deinit(allocator);
        for (app.panes.items) |pane| pane.deinit();
        app.panes.deinit(allocator);
    }
    app.vx.caps.rgb = true;
    app.initial_read_only = read_only;
    // 使用分号分隔的颜色参数，兼容 VS Code 和 Termux 等终端。
    app.vx.sgr = .legacy;
    const signals = try sys.signalFd(&.{ c.SIGWINCH, c.SIGCHLD, c.SIGHUP, c.SIGTERM, c.SIGINT });
    defer sys.close(signals);
    defer sys.unblockSignals() catch @panic("failed to restore workspace signals");
    app.geometry = try layout.Layout.init(allocator, app.size, .{ preferences.horizontal_gap, preferences.vertical_gap });
    defer app.geometry.deinit(allocator);
    if (name) |workspace_name| {
        try switching.open(&app, workspace_name, force);
    } else {
        const cwd = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);
        const canvas = app.geometry.canvas();
        app.focused = try app.create(cwd, .{ .cols = canvas.width - 2, .rows = canvas.height - 2 }, if (session) |value| .{ .initial = value } else app.newShell(), null);
    }
    const raw = try sys.RawTerminal.enter(app.termios);
    defer raw.restore();
    defer app.finishDisplay() catch {};
    try app.output.append(allocator, display.reset ++ "\x1b[?1049h\x1b[?2004h\x1b[>4;2m\x1b[>5u");
    app.vx.state.alt_screen = true;
    try app.vx.resize(allocator, &app.frame_writer.writer, .{ .cols = app.size.cols, .rows = app.size.rows, .x_pixel = 0, .y_pixel = 0 });
    try app.output.append(allocator, app.frame_writer.written());
    try app.arrange();
    const reason = loop(&app, signals) catch |err| {
        switching.shutdown(&app, signals, .interrupted) catch {};
        return err;
    };
    try switching.shutdown(&app, signals, reason);
}

const WorkspaceFds = std.enums.EnumArray(enum { signals, input, output, listener, reload, store_error }, c.struct_pollfd);
const PaneFds = std.enums.EnumArray(enum { pty, listener, control, closing, directory, startup }, c.struct_pollfd);
const input_high_water = protocol.max_queue - 32768;

fn preparePoll(app: *App, signals: c_int, fds: []c.struct_pollfd) sys.Deadline {
    const listener = app.reload_listener;
    const shared = WorkspaceFds.init(.{
        .signals = sys.pollFd(signals, true, false),
        .store_error = if (app.store) |store| sys.pollFd(store.error_fd, true, false) else sys.inactive,
        .input = sys.pollFd(0, app.focused.input.pending().len < input_high_water, false),
        .output = sys.pollFd(1, false, app.output.pending().len > 0),
        .listener = sys.pollFd(listener.fd, listener.request == null, false),
        .reload = if (listener.request) |r| sys.pollFd(r.fd, r.reply == null, r.reply != null) else sys.inactive,
    });
    fds[0..WorkspaceFds.len].* = shared.values;
    var deadline: sys.Deadline = .{};
    var parked_index = app.panes.items.len;
    for (app.parked.items) |group| {
        for (group.panes.items, parked_index..) |pane, i| {
            const events = PaneFds.init(.{
                .pty = if (pane.pty_eof) sys.inactive else sys.pollFd(pane.fd, true, pane.input.pending().len != 0),
                .listener = sys.pollFd(pane.listener, true, false),
                .control = sys.pollFd(pane.control orelse -1, true, pane.options_pending),
                .closing = sys.inactive,
                .directory = sys.inactive,
                .startup = sys.inactive,
            });
            paneFds(fds, i).* = events.values;
        }
        parked_index += group.panes.items.len;
    }
    const end = fds.len - if (app.picker) |*picker| picker.pollCount() else 0;
    if (app.picker) |*picker| picker.preparePoll(fds[end..], &deadline);
    switching.prepareRetiring(app, fds[end - app.retiring.items.len * 2 .. end]);
    if (app.resize_drag == null or app.resize_drag.?.capture == null) deadline.include(app.save_at);
    deadline.include(app.keys.deadline);
    deadline.include(app.reflow_at);
    if (listener.request) |request| deadline.include(request.deadline);
    if (app.dirty and app.output.pending().len == 0) deadline.include(app.next_frame);
    if (app.selection_drag) |drag| if (drag.pane) |pane| deadline.include(pane.selection.deadline);
    const reading = app.output.pending().len < input_high_water;
    for (app.panes.items, 0..) |pane, index| {
        const writing = pane.input.pending().len != 0 and pane.starting == null and !pane.options_pending and (!pane.managed or pane.attached != null);
        // 尺寸已通知 PTY。长历史重排前让输出短暂停留在内核，避免每个 SIGWINCH 都打断拖动。
        const defer_read = pane.needsHistoryReflow();
        const group = PaneFds.init(.{
            .pty = if (pane.pty_eof) sys.inactive else sys.pollFd(pane.fd, reading and !defer_read, writing),
            .listener = sys.pollFd(pane.listener, true, false),
            .control = sys.pollFd(pane.control orelse -1, true, pane.options_pending),
            .closing = if (pane.closing) |r| sys.pollFd(r.fd, true, r.input.pending().len > 0) else sys.inactive,
            .directory = if (pane.directory_request) |r| r.query.pollEvent() else sys.inactive,
            .startup = if (pane.starting) |r| sys.pollFd(r.fd, true, false) else sys.inactive,
        });
        paneFds(fds, index).* = group.values;
        if (pane.directory_request) |request| deadline.include(request.deadline);
        if (pane.closing) |request| deadline.include(request.deadline);
        if (pane.starting) |startup| deadline.include(startup.deadline);
        deadline.include(pane.hold_until);
    }
    return deadline;
}

fn paneFds(fds: []c.struct_pollfd, index: usize) *[PaneFds.len]c.struct_pollfd {
    return fds[WorkspaceFds.len + index * PaneFds.len ..][0..PaneFds.len];
}

fn processSignals(app: *App, signals: c_int) !bool {
    var info: c.struct_signalfd_siginfo = undefined;
    while ((try sys.read(signals, std.mem.asBytes(&info))) != null) {
        if (info.ssi_signo == c.SIGWINCH) {
            const size = try sys.Size.onResize(0) orelse continue;
            app.cancelResize();
            app.cancelSelection();
            app.size = size;
            try app.geometry.fit(app.size, app.geometry.gap);
            app.frame_writer.clearRetainingCapacity();
            try app.vx.resize(app.allocator, &app.frame_writer.writer, .{ .cols = app.size.cols, .rows = app.size.rows, .x_pixel = 0, .y_pixel = 0 });
            try app.output.append(app.allocator, app.frame_writer.written());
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
                for (app.retiring.items) |pane| {
                    if (pane.pid == pid) pane.pid = 0;
                }
                for (app.panes.items) |pane| {
                    if (pane.pid != pid) continue;
                    try pane.childExited(status);
                    break;
                } else for (app.parked.items) |group| {
                    for (group.panes.items) |pane| {
                        if (pane.pid == pid) try pane.childExited(status);
                    }
                }
            }
        } else return false;
    }
    return true;
}

fn updateTimers(app: *App, now: i64) !void {
    if (app.selection_drag) |drag| if (drag.pane) |pane| if (pane.selection.deadline) |until| {
        if (now >= until) {
            try pane.selection.tick(&pane.term, now);
            pane.render_pending = true;
            app.dirty = true;
        }
    };
    for (app.panes.items) |pane| if (pane.hold_until) |until| {
        if (now >= until) {
            pane.hold_until = null;
            pane.render_pending = true;
            if (app.visible(pane)) app.dirty = true;
        }
    };
}

fn processControl(pane: *Pane, events: PaneFds) !void {
    const app = pane.app;
    const allocator = app.allocator;
    if (events.get(.listener).revents & c.POLLIN != 0) {
        const fd = try sys.check(c.accept4(pane.listener, null, null, c.SOCK_CLOEXEC | c.SOCK_NONBLOCK), "accept(pane)");
        errdefer sys.close(fd);
        const peer = try config.peer(fd);
        if (peer.uid != c.getuid()) {
            return error.UnsafePaneClient;
        }
        if (pane.control) |previous| sys.close(previous);
        app.cancelConfirmation(pane);
        // shell 在 attach 前写入的命令不属于新连接，退出时只等它自己的输入排空。
        if (!pane.managed) pane.written = 0;
        pane.control = fd;
        pane.options_pending = false;
        return;
    }
    if (events.get(.control).revents & (c.POLLIN | c.POLLHUP) != 0) {
        var buffer: [8192]u8 = undefined;
        if (try sys.read(pane.control.?, &buffer)) |n| {
            app.cancelConfirmation(pane);
            if (pane.attached) |state| state.deinit();
            pane.attached = null;
            if (n == 0) {
                sys.close(pane.control.?);
                pane.control = null;
                pane.options_pending = false;
                if (!pane.managed) {
                    pane.detaching = false;
                    if (pane.binding.id != null) {
                        pane.binding = .{};
                        try switching.bindingChanged(pane);
                    }
                }
            } else {
                pane.attached = try std.json.parseFromSlice(context.State, allocator, buffer[0..n], .{ .allocate = .alloc_always });
                if (pane.managed or pane.attached.?.value.session_id != null) {
                    const state = pane.attached.?.value;
                    const id = state.session_id orelse return error.InvalidSessionIdentity;
                    const changed = pane.binding.id == null or !std.mem.eql(u8, &pane.binding.id.?, id) or
                        !std.mem.eql(u8, pane.binding.session(), state.session) or pane.binding.read_only != state.requested_read_only;
                    try pane.binding.set(state.session, id, state.requested_read_only);
                    if (changed) try switching.bindingChanged(pane);
                }
                if (app.configuration_packet != null and pane.attached.?.value.reloadable) {
                    pane.attached.?.value.detach = app.keys.bindings.detach;
                    pane.options_pending = true;
                }
            }
            if (app.visible(pane)) app.dirty = true;
        }
    }
    if (pane.control != null and events.get(.control).revents & c.POLLOUT != 0) try pane.flushOptions();
}

fn processPty(pane: *Pane, events: c_short) !void {
    const app = pane.app;
    if (!pane.options_pending and events & c.POLLOUT != 0 and events & (c.POLLHUP | c.POLLERR) == 0) try pane.flushInput();
    if (events & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) {
        var buffer: [16384]u8 = undefined;
        if (try sys.readPty(pane.fd, &buffer)) |n| {
            // 初始会话退出时，新启动的 shell 也要继承当前窗格尺寸。
            if (pane.reflow_pending) try app.finishReflow();
            if (n == 0) {
                pane.endOfStream();
                return;
            }
            pane.stream.nextSlice(buffer[0..n]);
            if (pane.response_error) |err| return err;
            pane.render_pending = true;
            if (pane.stream.handler.semantic_failure) return error.TerminalStateFailure;
            if (app.picker == null and app.visible(pane)) app.dirty = true;
            if (pane.awaiting_input_output and pane.hold_until == null) {
                if (pane == app.focused) app.next_frame = 0;
                pane.awaiting_input_output = false;
            }
        }
    }
}

const PaneResult = enum { active, removed };

fn processPane(app: *App, index: usize, events: PaneFds, now: i64) !PaneResult {
    const pane = app.panes.items[index];
    pane.pollStartup(events.get(.directory).revents, events.get(.startup).revents, now) catch |err| {
        if (err == error.OutOfMemory) return err;
        // 已保存的窗格在连接进程启动失败时仍属于原布局，允许在原位置重试。
        if (pane.binding.id != null) {
            if (pane.starting) |startup| sys.close(startup.fd);
            pane.starting = null;
            if (pane.pid != 0) try pane.childExited(1);
            pane.endOfStream();
            try app.splitFailure(err);
            return .active;
        }
        if (app.panes.items.len == 1) return err;
        try app.remove(index);
        try app.splitFailure(err);
        return .removed;
    };
    try processControl(pane, events);
    if (pane.closing) |*request| {
        const closed = request.poll(app.allocator, events.get(.closing).revents, now) catch |err| {
            try app.closeFailure(pane, err);
            return .active;
        };
        if (closed) {
            try app.remove(index);
            return .removed;
        }
    }
    processPty(pane, events.get(.pty).revents) catch |err| {
        if (err != error.TerminalResponseOverflow or app.panes.items.len == 1) return err;
        var message: [96]u8 = undefined;
        try app.message(try std.fmt.bufPrint(&message, "Pane {d} closed: TerminalResponseOverflow.", .{pane.number}));
        try app.remove(index);
        return .removed;
    };
    return .active;
}

fn loop(app: *App, signals: c_int) !switching.Exit {
    const allocator = app.allocator;
    const listener = app.reload_listener;
    var fds: std.ArrayList(c.struct_pollfd) = .empty;
    defer fds.deinit(allocator);
    event_loop: while (true) {
        const before = try sys.monotonicMilliseconds();
        _ = try listener.poll(allocator, 0, 0, before);
        if ((app.leaving and listener.request == null) or app.panes.items.len == 0) {
            if (!switching.hasOuter(app)) return .normal;
            try switching.restorePlain(app);
            continue;
        }
        try app.autosave(before);
        for (app.panes.items, 0..) |pane, index| {
            if (pane.pty_eof and pane.exit_status != null and pane.closing == null) {
                if (!try app.finishPane(index)) {
                    if (!switching.hasOuter(app)) return .normal;
                    try switching.restorePlain(app);
                }
                continue :event_loop;
            }
        }
        try app.closeRequested();
        if (app.panes.items.len == 0) continue;
        const reflow_due = if (app.reflow_at) |until| before >= until else false;
        if (reflow_due) {
            // 先读入重排期间积压的程序输出，避免用旧内容占用下一帧。
            try app.finishReflow();
        } else if (app.dirty and app.output.pending().len == 0 and before >= app.next_frame) {
            try app.draw();
            try app.output.flush(1, false);
        }
        var total = app.panes.items.len;
        for (app.parked.items) |group| total += group.panes.items.len;
        const retiring_offset = WorkspaceFds.len + total * PaneFds.len;
        const preview_offset = retiring_offset + app.retiring.items.len * 2;
        const previews = if (app.picker) |*picker| picker.pollCount() else 0;
        try fds.resize(allocator, preview_offset + previews);
        const deadline = preparePoll(app, signals, fds.items);
        _ = try deadline.poll(fds.items, "poll(workspace)");
        const now = try sys.monotonicMilliseconds();
        const events: WorkspaceFds = .{ .values = fds.items[0..WorkspaceFds.len].* };
        if (app.picker) |*picker| {
            if (picker.processPoll(fds.items[preview_offset..], now)) app.dirty = true;
        }
        try updateTimers(app, now);
        if (events.get(.signals).revents & c.POLLIN != 0 and !try processSignals(app, signals)) return .interrupted;
        if (events.get(.output).revents & (c.POLLHUP | c.POLLERR) != 0) return .interrupted;
        if (events.get(.output).revents & c.POLLOUT != 0) try app.output.flush(1, false);
        if (events.get(.store_error).revents & c.POLLIN != 0) app.store.?.check() catch |err| try app.workspaceError(err);
        switching.processRetiring(app, fds.items[retiring_offset..preview_offset]);
        if (try listener.poll(allocator, events.get(.listener).revents, events.get(.reload).revents, now)) {
            try switching.handleRequest(app);
            continue;
        }
        for (0..app.panes.items.len) |index| {
            const group: PaneFds = .{ .values = paneFds(fds.items, index).* };
            if (try processPane(app, index, group, now) == .removed) continue :event_loop;
        }
        var parked_index = app.panes.items.len;
        for (app.parked.items) |parked| {
            for (parked.panes.items, parked_index..) |pane, index| {
                const group: PaneFds = .{ .values = paneFds(fds.items, index).* };
                try processControl(pane, group);
                try processPty(pane, group.get(.pty).revents);
            }
            parked_index += parked.panes.items.len;
        }
        // 快捷键可能创建窗格。处理完这一轮所有描述符后再允许布局变化。
        const input = events.get(.input);
        if (input.revents & c.POLLIN == 0 or app.confirmation != null) if (app.keys.deadline) |until| if (now >= until) {
            try app.input(app.keys.expire());
        };
        // 重排历史期间可能已有新的鼠标坐标到达，绘制前再检查一次非阻塞输入。
        if (input.revents & (c.POLLIN | c.POLLHUP) != 0 or (app.resize_drag != null and input.events & c.POLLIN != 0)) {
            if (!try app.readInput(try sys.monotonicMilliseconds())) return .interrupted;
        }
    }
}
