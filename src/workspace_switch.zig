const std = @import("std");
const workspace = @import("workspace.zig");
const App = workspace.App;
const Pane = workspace.Pane;
const Start = workspace.Start;
const persistence = @import("workspace_store.zig");
const commands = @import("workspace_commands.zig");
const identity = @import("session_identity.zig");
const view = @import("workspace_view.zig");
const layout = @import("pane_layout.zig");
const sys = @import("sys.zig");
const c = sys.c;
const vaxis = @import("vaxis");

// 从普通分屏进入命名工作区时保留原有的 PTY。返回时使用当前终端尺寸投影原布局。
pub const Plain = struct {
    panes: std.ArrayList(*Pane),
    geometry: layout.Layout,
    focused: *Pane,
    zoomed: bool,

    pub fn deinit(self: *Plain, allocator: std.mem.Allocator) void {
        for (self.panes.items) |pane| pane.deinit();
        self.panes.deinit(allocator);
        self.geometry.deinit(allocator);
    }
};

pub fn restorePlain(app: *App) !void {
    const parked = app.plain.?;
    const gap = app.geometry.gap;
    try app.retiring.ensureUnusedCapacity(app.allocator, app.panes.items.len);
    app.cancelResize();
    try flush(app);
    app.cancelSelection();
    closePicker(app);
    for (app.panes.items) |pane| retire(app, pane);
    app.panes.deinit(app.allocator);
    app.geometry.deinit(app.allocator);
    app.store.?.deinit();
    app.store = null;
    app.plain = null;
    app.keys.named_workspace = false;
    app.save_at = null;
    app.leaving = false;
    app.mouse_pane = null;
    app.resize_drag = null;
    app.selection_drag = null;
    app.panes = parked.panes;
    app.geometry = parked.geometry;
    app.focused = parked.focused;
    app.zoomed = parked.zoomed;
    for (app.panes.items) |pane| pane.parked = false;
    app.geometry.fit(app.size, gap) catch try app.geometry.fit(app.size, app.geometry.gap);
    try app.arrange();
}

pub fn save(app: *App) !void {
    const store = app.store orelse return;
    if (store.read_only or app.save_at == null) return;
    const panes = try app.allocator.alloc(persistence.Pane, app.panes.items.len);
    defer app.allocator.free(panes);
    for (app.panes.items, panes) |pane, *record| {
        record.* = .{ .number = pane.number, .session = pane.binding.session(), .session_id = if (pane.binding.id) |*id| id else null, .read_only = pane.binding.read_only };
    }
    try store.save(&app.geometry, if (panes.len == 0) 0 else app.focused.number, panes);
    app.save_at = null;
}

pub fn flush(app: *App) !void {
    const store = app.store orelse return;
    try save(app);
    try store.flush();
}

fn ready(app: *App) !void {
    if (app.confirmation != null or app.keys.pasting) return error.WorkspaceBusy;
    for (app.panes.items) |pane| {
        if (pane.close_requested or pane.closing != null or pane.directory_request != null or pane.starting != null or
            (pane.managed and pane.attached == null and pane.inactive == null and pane.binding.id == null)) return error.WorkspaceBusy;
    }
    app.cancelResize();
    try app.finishReflow();
    try flush(app);
}

fn editor(app: *App, store: *persistence.Store) !void {
    if (try store.tryEdit()) return;
    if (try store.editorAddress(app.allocator)) |address| {
        defer app.allocator.free(address);
        var buffer: [128]u8 = undefined;
        const request = try std.fmt.bufPrint(&buffer, commands.release ++ "{s}", .{store.name});
        const reply = try @import("reload.zig").exchange(app.allocator, address, request);
        defer app.allocator.free(reply);
        if (!std.mem.eql(u8, reply, "ok")) return error.WorkspaceBusy;
    }
    if (!try store.tryEdit()) return error.WorkspaceBusy;
}

pub fn open(app: *App, name: []const u8, force: bool) !void {
    return openLayout(app, name, force, .create_or_open);
}

fn openLayout(app: *App, name: []const u8, force: bool, mode: enum { create_or_open, existing }) !void {
    try persistence.validateName(name);
    const current = app.store;
    const same = if (current) |store| std.mem.eql(u8, name, store.name) else false;
    if (same and !force) return;
    try ready(app);
    const store = if (same) current.? else switch (mode) {
        .create_or_open => try persistence.open(app.allocator, app.io, name),
        .existing => try persistence.openExisting(app.allocator, app.io, name),
    };
    var adopted = false;
    errdefer if (!adopted and !same) store.deinit();
    const upgrading = same and force and store.read_only;
    if (force) try editor(app, store);
    errdefer if (!adopted and upgrading) store.downgrade() catch {};
    const loaded = try store.load(app.allocator);
    defer if (loaded) |parsed| parsed.deinit();
    const snapshot = if (loaded) |parsed| parsed.value else null;
    try restore(app, store, snapshot, force, &adopted);
}

// 先构建目标布局，期间原有窗格和存档保持有效。只有目标可用时才移交复用的连接。
fn restore(app: *App, store: *persistence.Store, snapshot: ?persistence.Snapshot, force: bool, adopted: *bool) !void {
    const allocator = app.allocator;
    const gap = app.geometry.gap;
    var geometry = if (snapshot) |s| try s.layout(allocator, app.size, gap) else try layout.Layout.init(allocator, app.size, gap);
    errdefer if (!adopted.*) geometry.deinit(allocator);
    const records: []const persistence.Pane = if (snapshot) |s| s.panes else &.{};
    const count = @max(records.len, 1);
    const selected = if (snapshot) |s| s.focus else 0;
    var panes: std.ArrayList(*Pane) = .empty;
    try panes.ensureTotalCapacity(allocator, count);
    errdefer if (!adopted.*) {
        for (panes.items) |pane| if (std.mem.indexOfScalar(*Pane, app.panes.items, pane) == null) pane.deinit();
        panes.deinit(allocator);
    };
    try app.retiring.ensureUnusedCapacity(allocator, app.panes.items.len);
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = if (records.len == 0) try invocationDirectory(app, &path) else ".";
    for (0..count) |i| {
        const record: persistence.Pane = if (records.len != 0) records[i] else .{ .number = 0 };
        const observe = store.read_only or record.read_only;
        if (record.session_id) |id| {
            if (reusable(app, panes.items, id, observe, force)) |pane| {
                panes.appendAssumeCapacity(pane);
                continue;
            }
        }
        const rect = geometry.rect(i);
        const size: sys.Size = .{ .cols = rect.width - 2, .rows = rect.height - 2 };
        const start: Start = if (record.session_id) |id|
            .{ .managed = .{ .mode = if (observe) .read else if (force) .takeover else .restore, .target = id } }
        else if (records.len == 0 and !store.read_only) .{ .managed = .{ .mode = .new } } else .inactive;
        const pane = try app.allocatePane(cwd, size, start, null);
        panes.appendAssumeCapacity(pane);
        if (start == .inactive) pane.inactive = .ended;
        try pane.binding.set(record.session, record.session_id, record.read_only);
    }
    app.cancelSelection();
    app.mouse_pane = null;
    app.selection_drag = null;
    app.resize_drag = null;
    const previous_zoom = app.zoomed;
    app.zoomed = false;
    app.offset = .{ 0, 0 };
    if (app.status) |message| app.allocator.free(message);
    app.status = null;
    if (app.store == null and app.panes.items.len != 0) {
        for (app.panes.items) |old| old.parked = true;
        app.plain = .{ .panes = app.panes, .geometry = app.geometry, .focused = app.focused, .zoomed = previous_zoom };
    } else {
        for (app.panes.items) |old| {
            if (std.mem.indexOfScalar(*Pane, panes.items, old) == null) retire(app, old);
        }
        app.panes.deinit(allocator);
        app.geometry.deinit(allocator);
    }
    if (app.store) |previous| if (previous != store) previous.deinit();
    app.store = store;
    app.geometry = geometry;
    app.panes = panes;
    app.keys.named_workspace = true;
    for (panes.items, 0..) |pane, index| {
        if (records.len > 0) pane.number = records[index].number;
        if (pane.number == selected) app.focused = pane;
    }
    adopted.* = true;
    if (records.len == 0 and store.read_only) app.focused.inactive = .ended;
    try app.arrange();
}

fn invocationDirectory(app: *App, buffer: []u8) ![]const u8 {
    const request = app.reload_listener.request orelse return ".";
    const peer = try @import("config.zig").peer(request.fd);
    return sys.processDirectory(app.io, peer.pid, buffer) catch ".";
}

fn reusable(app: *const App, claimed: []const *Pane, id: []const u8, observe: bool, force: bool) ?*Pane {
    for (app.panes.items) |pane| {
        const state = (pane.attached orelse continue).value;
        if (!pane.managed or pane.detaching or pane.pty_eof) continue;
        if (state.read_only != observe or state.requested_read_only != observe or (force and state.read_only)) continue;
        if (!std.mem.eql(u8, state.session_id orelse continue, id)) continue;
        if (std.mem.indexOfScalar(*Pane, claimed, pane) == null) return pane;
    }
    return null;
}

fn retire(app: *App, pane: *Pane) void {
    if (pane.control == null or pane.pty_eof or pane.pid == 0) return pane.deinit();
    app.retiring.appendAssumeCapacity(pane);
}

pub fn prepareRetiring(app: *App, events: []c.struct_pollfd) void {
    for (app.retiring.items, 0..) |pane, i| {
        const writing = pane.input.pending().len != 0;
        events[2 * i] = sys.pollFd(pane.fd, true, writing);
        events[2 * i + 1] = sys.pollFd(pane.control.?, false, !writing and !pane.drain_sent);
    }
}

// 先排空客户端 PTY 里的粘贴，再让连接进程将已读的输入送完。慢会话不阻塞下一屏。
fn drain(pane: *Pane, pty: c_short, control: c_short) !bool {
    if ((control | pty) & (c.POLLHUP | c.POLLERR | c.POLLNVAL) != 0) return true;
    if (pty & c.POLLIN != 0) {
        var buffer: [16384]u8 = undefined;
        if (try sys.readPty(pane.fd, &buffer)) |n| if (n == 0) return true;
    }
    if (pty & c.POLLOUT != 0) try pane.flushInput();
    if (control & c.POLLOUT != 0 and !pane.drain_sent) {
        var packet: [13]u8 = undefined;
        packet[0..5].* = "drain".*;
        std.mem.writeInt(u64, packet[5..], pane.written, .little);
        pane.drain_sent = try sys.write(pane.control.?, &packet, true) == packet.len;
    }
    return false;
}

pub fn processRetiring(app: *App, events: []const c.struct_pollfd) void {
    var i = app.retiring.items.len;
    while (i > 0) {
        i -= 1;
        const pane = app.retiring.items[i];
        if (drain(pane, events[2 * i].revents, events[2 * i + 1].revents) catch true) {
            _ = app.retiring.swapRemove(i);
            pane.deinit();
        }
    }
}

pub const Exit = enum { normal, interrupted };

pub fn shutdown(app: *App, signals: c_int, reason: Exit) !void {
    if (app.store != null) app.cancelResize();
    // 即使存档失败也要把已接受的输入送完。
    const saved = flush(app);
    if (app.store != null) {
        try app.retiring.ensureUnusedCapacity(app.allocator, app.panes.items.len);
        for (app.panes.items) |pane| retire(app, pane);
        app.panes.clearRetainingCapacity();
    }
    // 返回普通分屏后也可能有尚未送完的输入。正常退出时只要终端仍在，就允许用户等待或取消。
    if (app.retiring.items.len != 0) try waitForDrains(app, signals, reason);
    return saved;
}

fn waitForDrains(app: *App, signals: c_int, reason: Exit) !void {
    const events = try app.allocator.alloc(c.struct_pollfd, 2 + app.retiring.items.len * 2);
    defer app.allocator.free(events);
    const delay_ms: i64 = if (reason == .normal) 1000 else 10000;
    var deadline: sys.Deadline = .{ .at = try sys.monotonicMilliseconds() + delay_ms };
    while (app.retiring.items.len > 0) {
        if (deadline.timeout(try sys.monotonicMilliseconds()) == 0) {
            // 终端已断开或进程被终止时才限制清理时间，避免遗留无法交互的客户端。
            if (reason == .interrupted) return error.PendingInputDiscarded;
            try app.showDrainPrompt();
            deadline = .{};
        }
        const active = events[0 .. 2 + app.retiring.items.len * 2];
        active[0] = sys.pollFd(signals, true, false);
        active[1] = if (deadline.at == null) sys.pollFd(0, true, false) else sys.inactive;
        prepareRetiring(app, active[2..]);
        _ = try deadline.poll(active, "poll(workspace drain)");
        processRetiring(app, active[2..]);
        if (app.retiring.items.len == 0) break;
        if (active[0].revents & c.POLLIN != 0) {
            var info: c.struct_signalfd_siginfo = undefined;
            while ((try sys.read(signals, std.mem.asBytes(&info))) != null) {
                if (info.ssi_signo != c.SIGCHLD and info.ssi_signo != c.SIGWINCH) return error.PendingInputDiscarded;
            }
        }
        if (active[1].revents != 0) {
            var buffer: [256]u8 = undefined;
            const n = try sys.readPty(0, &buffer) orelse continue;
            if (n == 0 or std.mem.indexOfScalar(u8, buffer[0..n], 3) != null) return error.PendingInputDiscarded;
        }
    }
}

pub fn finishManaged(app: *App, pane: *Pane, status: c_int) !bool {
    if (pane.detaching and app.panes.items.len == 1) return false;
    const alive = if (pane.binding.id) |*id| blk: {
        const name = identity.resolveLive(app.allocator, id) catch break :blk false;
        app.allocator.free(name);
        break :blk true;
    } else false;
    if (pane.fd >= 0) sys.close(pane.fd);
    if (pane.control) |fd| sys.close(fd);
    if (pane.attached) |state| state.deinit();
    pane.attached = null;
    pane.control = null;
    pane.options_pending = false;
    pane.fd = -1;
    pane.pty_eof = false;
    pane.exit_status = null;
    pane.inactive = if (alive) (if (status == 0) .detached else .unavailable) else .ended;
    pane.detaching = false;
    if (pane.binding.id == null) app.scheduleSave();
    app.dirty = true;
    app.repaint = true;
    return true;
}

fn restart(app: *App, start: Start) !void {
    const old = app.focused;
    const pane = try app.allocatePane(".", .{ .cols = old.rect.width - 2, .rows = old.rect.height - 2 }, start, null);
    pane.number = old.number;
    pane.rect = old.rect;
    pane.binding = old.binding;
    app.cancelSelection();
    app.mouse_pane = null;
    app.panes.items[app.focusedIndex()] = pane;
    app.focused = pane;
    old.deinit();
    app.dirty = true;
    app.repaint = true;
}

pub fn inactiveInput(app: *App, key: vaxis.Key) !void {
    const pane = app.focused;
    const reason = pane.inactive.?;
    const enter = key.matchExact(vaxis.Key.enter, .{}) or key.matchExact(vaxis.Key.kp_enter, .{});
    if (enter and reason != .ended) {
        const mode: @import("protocol.zig").WorkspaceAttach.Mode = if (app.readOnly() or pane.binding.read_only) .read else .restore;
        if (pane.binding.id) |*id| try restart(app, .{ .managed = .{ .mode = mode, .target = id } });
        return;
    }
    if (app.readOnly()) return;
    if (key.matchExact('s', .{})) return showPicker(app, .sessions);
    if (key.matchExact('n', .{}) or enter) return restart(app, app.newShell());
}

pub fn showPicker(app: *App, tab: view.Picker.Tab) !void {
    const store = app.store orelse return;
    try ready(app);
    app.cancelSelection();
    app.picker = try view.Picker.init(app.allocator, app.io, store.name, tab, app.focused.inactive != null);
    app.dirty = true;
    app.repaint = true;
}

pub fn closePicker(app: *App) void {
    if (app.picker) |*picker| picker.deinit();
    app.picker = null;
    app.dirty = true;
    app.repaint = true;
    app.next_frame = 0;
}

pub fn pick(app: *App, event: vaxis.Event) !void {
    const picker = &app.picker.?;
    const action = try picker.input(event, app.size.rows);
    app.dirty = true;
    app.next_frame = 0;
    if (action == .waiting) return;
    var chosen = picker.*;
    app.picker = null;
    defer chosen.deinit();
    app.repaint = true;
    if (action == .cancel) return;
    if (action == .leave) {
        try ready(app);
        app.leaving = true;
        return;
    }
    if (chosen.tab == .workspaces) return openLayout(app, chosen.name(), action == .takeover, .existing);
    if (app.readOnly()) return error.WorkspaceReadOnly;
    const id = &chosen.sessions[chosen.selected].id;
    const live = try identity.resolveLive(app.allocator, id);
    defer app.allocator.free(live);
    if (app.focused.inactive != null) return restart(app, .{ .managed = .{ .mode = .restore, .target = id } });
    return app.split(if (action == .down) .down else .right, id);
}

pub fn cycle(app: *App, forward: bool) !void {
    const current = app.store orelse return;
    try ready(app);
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const names = try persistence.names(arena.allocator(), app.io);
    if (names.len < 2) return;
    for (names, 0..) |name, i| {
        if (!std.mem.eql(u8, name, current.name)) continue;
        const index = if (forward) (i + 1) % names.len else (i + names.len - 1) % names.len;
        return openLayout(app, names[index], false, .existing);
    }
}

fn handleControl(app: *App, message: []const u8) !void {
    if (std.mem.startsWith(u8, message, commands.open)) return open(app, message[commands.open.len..], false);
    if (std.mem.startsWith(u8, message, commands.takeover)) {
        const name = message[commands.takeover.len..];
        if (name.len != 0) return open(app, name, true);
        return open(app, (app.store orelse return error.NotInsideWorkspace).name, true);
    }
    const store = app.store orelse return error.NotInsideWorkspace;
    if (std.mem.eql(u8, message, commands.leave)) {
        try ready(app);
        app.leaving = true;
    } else if (std.mem.startsWith(u8, message, commands.release)) {
        if (!std.mem.eql(u8, store.name, message[commands.release.len..]) or store.read_only) return error.WorkspaceBusy;
        try ready(app);
        try store.downgrade();
        app.leaving = true;
    } else return error.InvalidWorkspaceRequest;
}

pub fn handleRequest(app: *App) !void {
    const listener = app.reload_listener;
    const message = listener.command[0..listener.command_len];
    if (std.mem.eql(u8, message, "reload")) return app.reloadConfiguration();
    var buffer: [160]u8 = undefined;
    if (std.mem.eql(u8, message, commands.current)) {
        flush(app) catch |err| try app.workspaceError(err);
        const name = if (app.store) |store| store.name else "";
        return listener.respond(app.allocator, try std.fmt.bufPrint(&buffer, "name:{s}", .{name}));
    }
    if (app.picker != null) closePicker(app);
    handleControl(app, message) catch |err| {
        const reply = try std.fmt.bufPrint(&buffer, "imx: {s}\n", .{@errorName(err)});
        return listener.respond(app.allocator, reply);
    };
    try listener.respond(app.allocator, "ok");
}
