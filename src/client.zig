const std = @import("std");
const vaxis = @import("vaxis");
const sys = @import("sys.zig");
const c = sys.c;
const protocol = @import("protocol.zig");
const config = @import("config.zig");
const registry = @import("registry.zig");
const connection = @import("connection.zig");
const keyboard = @import("keyboard.zig");
const display = @import("display.zig");
const pane_context = @import("pane_context.zig");
const readonly = @import("readonly.zig");
const settings = @import("settings.zig");

pub fn command(allocator: std.mem.Allocator, fd: c_int, tag: protocol.Tag, payload: []const u8, created_format: [:0]const u8) !void {
    const customized = tag == .list and !std.mem.eql(u8, created_format, sys.default_created_format);
    const options: protocol.ListOptions = .{ .table = c.isatty(1) != 0, .created_format = created_format };
    const formatted = if (customized) try std.json.Stringify.valueAlloc(allocator, .{ .table = options.table, .created_format = options.created_format }, .{}) else null;
    defer if (formatted) |bytes| allocator.free(bytes);
    const request = formatted orelse if (tag == .list and options.table and try sameBackendExecutable(fd)) "table" else payload;
    try protocol.send(fd, tag, request);
    return receive(allocator, fd, if (tag == .rename) .rename else if (customized) .created_format else .normal);
}

pub fn completeNames(allocator: std.mem.Allocator, fd: c_int, prefix: []const u8) !void {
    const options: protocol.ListOptions = .{ .names_only = true, .prefix = prefix };
    const request = try std.json.Stringify.valueAlloc(allocator, options, .{});
    defer allocator.free(request);
    try protocol.send(fd, .list, request);
    return receive(allocator, fd, .completion);
}

const Response = enum { normal, created_format, completion, rename };

fn receive(allocator: std.mem.Allocator, fd: c_int, context: Response) !void {
    var acknowledged = false;
    while (true) {
        var header: [8]u8 = undefined;
        sys.readExact(fd, &header) catch |err| {
            if (err == error.ConnectionClosed and acknowledged) return;
            return err;
        };
        const message = try protocol.decodeHeader(&header);
        const bytes = try allocator.alloc(u8, message.len);
        defer allocator.free(bytes);
        try sys.readExact(fd, bytes);
        switch (message.tag) {
            .ok => {
                if (acknowledged or bytes.len != 0) return error.InvalidMessage;
                acknowledged = true;
            },
            .output => {
                if (!acknowledged) return error.InvalidMessage;
                try sys.writeAll(1, bytes, false);
            },
            .failure => {
                if (std.mem.eql(u8, bytes, "InvalidMessage")) {
                    switch (context) {
                        .created_format => return error.CreatedFormatUnsupportedByBackend,
                        .completion => return error.CompletionUnsupportedByBackend,
                        .rename => return error.RenameUnsupportedByBackend,
                        .normal => {},
                    }
                }
                try sys.writeAll(2, "imx: ", false);
                try sys.writeAll(2, bytes, false);
                try sys.writeAll(2, "\n", false);
                return error.RequestFailed;
            },
            else => return error.InvalidMessage,
        }
    }
}

fn sameBackendExecutable(fd: c_int) !bool {
    const credentials = try config.peer(fd);
    var path: [64]u8 = undefined;
    const executable = try std.fmt.bufPrintSentinel(&path, "/proc/{d}/exe", .{credentials.pid}, 0);
    var own: c.struct_statx = undefined;
    var backend: c.struct_statx = undefined;
    _ = try sys.check(c.statx(c.AT_FDCWD, "/proc/self/exe", 0, c.STATX_INO, &own), "statx(client executable)");
    _ = try sys.check(c.statx(c.AT_FDCWD, executable, 0, c.STATX_INO, &backend), "statx(backend executable)");
    if (own.stx_mask & backend.stx_mask & c.STATX_INO == 0) return error.IncompleteFileMetadata;
    return own.stx_dev_major == backend.stx_dev_major and own.stx_dev_minor == backend.stx_dev_minor and own.stx_ino == backend.stx_ino;
}

fn attachPayload(allocator: std.mem.Allocator, io: std.Io, name: []const u8) ![]u8 {
    const size = try sys.Size.get(0);
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const shell = config.env("SHELL") orelse "/bin/sh";
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try payload.appendSlice(allocator, &size.encode());
    for ([_][]const u8{ name, cwd, shell }) |field| {
        try payload.appendSlice(allocator, field);
        try payload.append(allocator, 0);
    }
    var environ = c.environ;
    while (environ[0] != null) : (environ += 1) {
        const entry = std.mem.span(environ[0]);
        if (std.mem.startsWith(u8, entry, protocol.client_marker_prefix)) continue;
        if (std.mem.startsWith(u8, entry, protocol.rename_marker_prefix)) continue;
        if (std.mem.startsWith(u8, entry, protocol.readonly_marker_prefix)) continue;
        if (std.mem.startsWith(u8, entry, pane_context.binding_variable ++ "=")) continue;
        try payload.appendSlice(allocator, entry);
        try payload.append(allocator, 0);
    }
    try payload.appendSlice(allocator, protocol.client_marker ++ "\x00");
    try payload.appendSlice(allocator, protocol.rename_marker ++ "\x00");
    if (pane_context.supportsReadOnly()) try payload.appendSlice(allocator, protocol.readonly_marker ++ "\x00");
    if (payload.items.len > protocol.max_payload) return error.EnvironmentTooLarge;
    return payload.toOwnedSlice(allocator);
}

fn acknowledgement(allocator: std.mem.Allocator, fd: c_int, reply: []u8) !?[]u8 {
    var header: [8]u8 = undefined;
    try sys.readExact(fd, &header);
    const response = try protocol.decodeHeader(&header);
    if (response.tag == .failure) {
        const text = try allocator.alloc(u8, response.len);
        errdefer allocator.free(text);
        try sys.readExact(fd, text);
        return text;
    }
    if (response.tag != .ok or response.len != reply.len) return error.InvalidMessage;
    try sys.readExact(fd, reply);
    return null;
}

fn requireAcknowledgement(allocator: std.mem.Allocator, fd: c_int, switching: bool, read_only: bool) !void {
    if (try acknowledgement(allocator, fd, &.{})) |failure| {
        defer allocator.free(failure);
        if (read_only and std.mem.eql(u8, failure, "InvalidMessage")) return error.ReadOnlyUnsupportedByBackend;
        if (switching and std.mem.eql(u8, failure, "InvalidMessage")) return error.SwitchUnsupportedByBackend;
        return report(failure);
    }
}

fn report(failure: []const u8) !void {
    try sys.writeAll(2, "imx: ", false);
    try sys.writeAll(2, failure, false);
    try sys.writeAll(2, "\n", false);
    return error.RequestFailed;
}

const Attachment = struct {
    requested_read_only: bool,
    workspace: ?protocol.WorkspaceReply = null,

    fn connect(self: *Attachment, allocator: std.mem.Allocator, fd: c_int, payload: []const u8, managed: ?protocol.WorkspaceAttach) !?[]u8 {
        if (self.requested_read_only and !pane_context.supportsReadOnly()) return error.ReadOnlyUnsupportedByWorkspace;
        var response: [33]u8 = undefined;
        if (managed) |request| {
            try request.sendRequest(fd, payload);
        } else try protocol.send(fd, if (self.requested_read_only) .attach_readonly else .attach, payload);
        if (try acknowledgement(allocator, fd, if (managed != null) &response else &.{})) |failure| {
            if ((managed != null or self.requested_read_only) and std.mem.eql(u8, failure, "InvalidMessage")) {
                allocator.free(failure);
                return if (managed != null) error.WorkspaceUnsupportedByBackend else error.ReadOnlyUnsupportedByBackend;
            }
            return failure;
        }
        if (managed) |request| {
            const reply = try protocol.WorkspaceReply.decode(response);
            if (request.mode.byId() and !std.mem.eql(u8, &reply.id, request.expected_id)) return error.SessionNotFound;
            if (self.requested_read_only and !reply.read_only) return error.InvalidMessage;
            self.workspace = reply;
        }
        return null;
    }

    fn readOnly(self: *const Attachment) bool {
        return if (self.workspace) |reply| reply.read_only else self.requested_read_only;
    }

    fn notify(self: *const Attachment, allocator: std.mem.Allocator, context: c_int, name: []const u8, directory: []const u8, detach: keyboard.Binding) !void {
        try pane_context.send(allocator, context, .{
            .session = name,
            .directory = directory,
            .detach = detach,
            .read_only = self.readOnly(),
            .reloadable = true,
            .session_id = if (self.workspace) |*reply| &reply.id else null,
            .requested_read_only = self.requested_read_only,
        });
    }
};

pub fn switchSession(allocator: std.mem.Allocator, io: std.Io, root: *const config.Config, source: []const u8, name: []const u8, read_only: bool) !void {
    const fd = try connection.open(allocator, io, root, source, false);
    defer sys.close(fd);
    const payload = try attachPayload(allocator, io, name);
    defer allocator.free(payload);
    try protocol.send(fd, .switch_prepare, name);
    try requireAcknowledgement(allocator, fd, true, read_only);
    // 保持连接，防止新后台在终端完成切换前因没有客户端而退出。
    const target = try connection.open(allocator, io, root, name, !read_only);
    defer sys.close(target);
    try sys.socketTimeout(fd, 15_000);
    try protocol.send(fd, if (read_only) .switch_readonly else .switch_session, payload);
    try requireAcknowledgement(allocator, fd, false, read_only);
}

const SwitchAttempt = union(enum) { ready: c_int, failed: []u8 };

fn prepareSwitch(allocator: std.mem.Allocator, io: std.Io, root: *const config.Config, bytes: []const u8, managed: bool, next: *Attachment) !SwitchAttempt {
    const workspace = config.env(pane_context.workspace_variable);
    const payload = if (workspace) |address|
        try std.fmt.allocPrint(allocator, "{s}" ++ pane_context.workspace_variable ++ "={s}\x00", .{ bytes, address })
    else
        try allocator.dupe(u8, bytes);
    defer allocator.free(payload);
    if (payload.len > protocol.max_payload) return error.EnvironmentTooLarge;
    const request = try protocol.Attach.decode(payload);
    try config.validateName(request.name);
    var endpoint = (try root.session(io, request.name, false)) orelse return error.SessionNotFound;
    defer endpoint.deinit();
    const fd = (try endpoint.connect()) orelse return error.SessionNotFound;
    errdefer sys.close(fd);
    const size = try sys.Size.get(0);
    @memcpy(payload[0..4], &size.encode());
    const mode: ?protocol.WorkspaceAttach = if (managed) .{ .mode = if (next.requested_read_only) .observe else .switch_session } else null;
    if (try next.connect(allocator, fd, payload, mode)) |failure| {
        sys.close(fd);
        return .{ .failed = failure };
    }
    try sys.socketTimeout(fd, 0);
    _ = try sys.nonblocking(fd, true);
    return .{ .ready = fd };
}

pub fn attach(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, initial_fd: c_int, name: []const u8, root: *const config.Config, records: *const registry.Registry, preferences: settings.Settings, read_only: bool, managed: ?protocol.WorkspaceAttach) !void {
    var bindings = preferences.keybindings;
    var mouse_enabled = preferences.mouse_enabled;
    var fd = initial_fd;
    defer sys.close(fd);
    var attached = Attachment{ .requested_read_only = read_only };
    const payload = try attachPayload(allocator, io, name);
    defer allocator.free(payload);
    if (try attached.connect(allocator, fd, payload, managed)) |failure| {
        defer allocator.free(failure);
        return report(failure);
    }
    const pane = try pane_context.connect();
    defer if (pane) |context| sys.close(context);
    const reloadable = pane != null and config.env(pane_context.workspace_variable) != null;
    if (reloadable) _ = try sys.nonblocking(pane.?, true);
    try sys.socketTimeout(fd, 0);
    const signal = try sys.signalFd(&.{ c.SIGWINCH, c.SIGTERM, c.SIGHUP, c.SIGINT });
    defer sys.close(signal);
    defer sys.unblockSignals() catch @panic("failed to restore signal mask");
    _ = try sys.nonblocking(fd, true);
    const raw = try sys.RawTerminal.enter(try sys.RawTerminal.attributes());
    defer {
        const result = display.restore();
        raw.restore();
        result catch |err| {
            if (err != error.ConnectionClosed) std.process.exit(1);
        };
    }
    if (pane) |context| try attached.notify(allocator, context, name, root.path, bindings.detach);
    try records.unlock();
    var input: protocol.Queue = .{};
    defer input.deinit(allocator);
    var output: protocol.Queue = .{};
    defer output.deinit(allocator);
    var viewer: ?readonly.View = null;
    defer if (viewer) |*view| view.deinit();
    if (attached.readOnly()) {
        viewer = try readonly.View.init(allocator, io, environ, name);
        try viewer.?.start(&output, mouse_enabled);
    }
    var reader: protocol.Reader = .{};
    defer reader.deinit(allocator);
    var connected = true;
    var detaching = false;
    var received_total: u64 = 0;
    var drain_to: ?u64 = null;
    var keys: keyboard.Input = .{ .bindings = bindings, .report_events = attached.readOnly() };
    var prepared: ?c_int = null;
    var pending_attachment: Attachment = undefined;
    defer if (prepared) |next| sys.close(next);
    var prepared_name: ?[]u8 = null;
    defer if (prepared_name) |value| allocator.free(value);
    var switch_deadline: i64 = 0;
    client_loop: while (connected or output.pending().len > 0 or (viewer != null and viewer.?.dirty)) {
        if (viewer) |*view| {
            if (view.dirty and output.pending().len == 0 and try sys.monotonicMilliseconds() >= view.frameDeadline()) try view.draw(&output);
        }
        if (connected) {
            if (keys.deadline) |deadline| {
                if (try sys.monotonicMilliseconds() >= deadline) {
                    const result = keys.expire();
                    if (viewer) |*view| {
                        if (closeReadOnly(bindings, result)) return;
                        try view.input(result, bindings, &output);
                    } else if (result.bytes.len != 0) try input.message(allocator, .input, result.bytes);
                    if (result.action != null) {
                        detaching = true;
                        if (input.pending().len == 0) return;
                    }
                }
            }
        }
        const Fds = std.enums.EnumArray(enum { input, server, signal, output, options }, c.struct_pollfd);
        var pollfds = Fds.init(.{
            .input = if (connected and !detaching and prepared == null)
                sys.pollFd(0, input.pending().len < protocol.max_queue - keyboard.Input.read_size * 2 - 16, false)
            else
                sys.inactive,
            .server = if (connected)
                sys.pollFd(fd, output.pending().len < protocol.max_queue - protocol.max_payload - 8, input.pending().len > 0)
            else
                sys.inactive,
            .signal = sys.pollFd(signal, true, false),
            .output = if (output.pending().len > 0) sys.pollFd(1, false, true) else sys.inactive,
            .options = if (reloadable) sys.pollFd(pane.?, true, false) else sys.inactive,
        });
        var deadline: sys.Deadline = .{};
        const now = try sys.monotonicMilliseconds();
        if (prepared != null) {
            if (now >= switch_deadline) return error.SwitchTimeout;
            deadline.include(switch_deadline);
        }
        if (connected) deadline.include(keys.deadline) else deadline.include(now + 100);
        if (viewer) |*view| {
            if (view.dirty and output.pending().len == 0) deadline.include(view.frameDeadline());
        }
        if (!try deadline.poll(&pollfds.values, "poll(client)")) {
            if (!connected and output.pending().len > 0) return error.TerminalOutputBlocked;
            continue;
        }
        if (pollfds.get(.signal).revents & c.POLLIN != 0) {
            var info: c.struct_signalfd_siginfo = undefined;
            while ((try sys.read(signal, std.mem.asBytes(&info))) != null) {
                if (info.ssi_signo == c.SIGWINCH) {
                    const next_size = try sys.Size.onResize(0) orelse continue;
                    if (viewer) |*view| {
                        try view.resize(&output, next_size);
                    } else {
                        try input.message(allocator, .resize, &next_size.encode());
                    }
                } else return;
            }
        }
        if (reloadable and (pollfds.get(.options).revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0 or pollfds.get(.input).revents & c.POLLIN != 0)) {
            var buffer: [8192]u8 = undefined;
            while (try sys.read(pane.?, &buffer)) |n| {
                if (n == 0) return;
                if (managed != null and n == 13 and std.mem.eql(u8, buffer[0..5], "drain")) {
                    drain_to = std.mem.readInt(u64, buffer[5..13], .little);
                    break;
                }
                const options = try std.json.parseFromSlice(pane_context.Options, allocator, buffer[0..n], .{});
                defer options.deinit();
                bindings = options.value.keybindings;
                keys.bindings = bindings;
                if (mouse_enabled != options.value.mouse_enabled) {
                    mouse_enabled = options.value.mouse_enabled;
                    if (viewer != null) try output.append(allocator, if (mouse_enabled) "\x1b[?1000h\x1b[?1006h" else "\x1b[?1000l\x1b[?1006l");
                }
            }
        }
        if (pollfds.get(.input).revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) {
            var buffer: [keyboard.Input.read_size]u8 = undefined;
            if (try sys.readPty(0, &buffer)) |n| {
                if (n == 0) return;
                received_total += n;
                const received = try sys.monotonicMilliseconds();
                if (viewer) |*view| {
                    var remaining: []const u8 = buffer[0..n];
                    while (remaining.len > 0) {
                        const result = try keys.nextEvent(&remaining, received);
                        if (closeReadOnly(bindings, result)) return;
                        try view.input(result, bindings, &output);
                    }
                } else {
                    const result = try keys.feed(buffer[0..n], received);
                    if (result.bytes.len != 0) try input.message(allocator, .input, result.bytes);
                    if (result.action) |action| {
                        switch (action) {
                            .detach => detaching = true,
                            else => unreachable,
                        }
                        if (input.pending().len == 0) return;
                    }
                }
            }
        }
        // 控制消息和 PTY 使用不同的通道。切换工作区时需要等到已写入 PTY 的输入全部到达。
        if (drain_to) |target| {
            if (received_total >= target) {
                const pending = keys.takePending();
                if (viewer == null and pending.len != 0) try input.message(allocator, .input, pending);
                detaching = true;
                drain_to = null;
            }
        }
        if (pollfds.get(.server).revents & c.POLLIN != 0) {
            connected = reader.receive(allocator, fd) catch |err| switch (err) {
                error.ConnectionClosed => false,
                else => return err,
            };
            while (try reader.next()) |msg| {
                switch (msg.tag) {
                    .output => if (viewer) |*view| try view.receive(msg.payload) else try output.append(allocator, msg.payload),
                    .resize => {
                        if (viewer) |*view| try view.sourceSize(try sys.Size.decode(msg.payload)) else return error.InvalidMessage;
                    },
                    .renamed => {
                        try config.validateName(msg.payload);
                        if (viewer) |*view| try view.rename(msg.payload);
                        if (pane) |context| try attached.notify(allocator, context, msg.payload, root.path, bindings.detach);
                    },
                    .switch_session, .switch_readonly => {
                        if (prepared != null) return error.InvalidMessage;
                        const pending = keys.takePending();
                        if (viewer == null and pending.len != 0) try input.message(allocator, .input, pending);
                        pending_attachment = .{ .requested_read_only = msg.tag == .switch_readonly };
                        const attempt = prepareSwitch(allocator, io, root, msg.payload, managed != null, &pending_attachment) catch |err| {
                            if (err == error.OutOfMemory) return err;
                            try input.message(allocator, .switch_result, @errorName(err));
                            continue;
                        };
                        switch (attempt) {
                            .ready => |next| {
                                prepared = next;
                                const request = try protocol.Attach.decode(msg.payload);
                                prepared_name = try allocator.dupe(u8, request.name);
                                switch_deadline = try sys.monotonicMilliseconds() + 2000;
                                try input.message(allocator, .switch_result, "");
                            },
                            .failed => |failure| {
                                defer allocator.free(failure);
                                try input.message(allocator, .switch_result, failure);
                            },
                        }
                    },
                    .switch_commit => {
                        if (msg.payload.len != 0) return error.InvalidMessage;
                        const next = prepared orelse return error.InvalidMessage;
                        sys.close(fd);
                        fd = next;
                        prepared = null;
                        attached = pending_attachment;
                        if (pane) |context| try attached.notify(allocator, context, prepared_name.?, root.path, bindings.detach);
                        if (viewer) |*view| view.deinit();
                        viewer = null;
                        output.deinit(allocator);
                        output = .{};
                        if (attached.readOnly()) {
                            viewer = try readonly.View.init(allocator, io, environ, prepared_name.?);
                            try viewer.?.start(&output, mouse_enabled);
                        } else try output.append(allocator, display.reset);
                        allocator.free(prepared_name.?);
                        prepared_name = null;
                        reader.deinit(allocator);
                        reader = .{};
                        input.deinit(allocator);
                        input = .{};
                        keys = .{ .bindings = bindings, .report_events = attached.readOnly() };
                        connected = true;
                        continue :client_loop;
                    },
                    .switch_cancel => {
                        if (msg.payload.len != 0) return error.InvalidMessage;
                        if (prepared) |next| sys.close(next);
                        prepared = null;
                        if (prepared_name) |value| allocator.free(value);
                        prepared_name = null;
                    },
                    .failure => return error.RequestFailed,
                    else => return error.InvalidMessage,
                }
            }
        }
        if (pollfds.get(.server).revents & c.POLLOUT != 0) {
            input.flush(fd, true) catch |err| switch (err) {
                error.ConnectionClosed => connected = false,
                else => return err,
            };
        }
        if (detaching and input.pending().len == 0) return;
        if (pollfds.get(.output).revents & c.POLLOUT != 0) try output.flush(1, false);
        if (pollfds.get(.output).revents & (c.POLLHUP | c.POLLERR) != 0) return;
        if (pollfds.get(.server).revents & c.POLLERR != 0) connected = false;
        // POLLHUP 可以和未读取的数据同时到达，继续读取直到取得 EOF。
        if (pollfds.get(.server).revents & c.POLLHUP != 0 and pollfds.get(.server).revents & c.POLLIN == 0) connected = false;
    }
}

fn closeReadOnly(bindings: keyboard.Bindings, result: keyboard.Input.Result) bool {
    if (result.action == .detach) return true;
    const event = result.event orelse return false;
    if (event != .key_press) return false;
    const key = event.key_press;
    if (bindings.select_all.matches(key, result.bytes) or bindings.copy_selection.matches(key, result.bytes)) return false;
    return key.matchExact('q', .{}) or key.matchExact(vaxis.Key.escape, .{}) or
        bindings.close_pane.matches(key, result.bytes);
}
