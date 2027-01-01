const std = @import("std");
const vaxis = @import("vaxis");
const config = @import("config.zig");
const settings = @import("settings.zig");
const sys = @import("sys.zig");
const identity = @import("session_identity.zig");
const store = @import("workspace_store.zig");
const render = @import("pane_render.zig");
const Tile = @import("workspace_preview.zig").Tile;

fn text(screen: *vaxis.Screen, x: u16, y: u16, value: []const u8, style: vaxis.Style) void {
    if (x >= screen.width or y >= screen.height) return;
    for (0..@min(value.len, screen.width - x)) |i| screen.writeCell(@intCast(x + i), y, .{ .char = .{ .grapheme = value[i..][0..1] }, .style = style });
}

// 按可见终端宽度居中。只写边框行，不改变窗格尺寸、鼠标命中区域或 PTY 内容。
pub fn label(screen: *vaxis.Screen, name: []const u8, options: settings.Workspace) void {
    if (!options.show_name or screen.width < 9) return;
    const rgb = options.name_color;
    const style: vaxis.Style = .{ .fg = .{ .rgb = .{ rgb.r, rgb.g, rgb.b } }, .bold = true };
    const n: u16 = @intCast(@min(name.len, screen.width - 6));
    const x = (screen.width - n - 4) / 2;
    const y = screen.height - 1;
    text(screen, x, y, " [", style);
    text(screen, x + 2, y, name[0..n], style);
    if (name.len > n) screen.writeCell(x + n + 1, y, .{ .char = .{ .grapheme = "…" }, .style = style });
    text(screen, x + n + 2, y, "] ", style);
}

pub const Inactive = enum { detached, ended, unavailable, local_shell };

pub fn placeholder(screen: *vaxis.Screen, rect: render.Rect, offset: [2]u16, reason: Inactive, focused: bool, read_only: bool) void {
    const left = (rect.x + 1) -| offset[0];
    const right = @min(screen.width, (rect.x + rect.width - 1) -| offset[0]);
    const top = (rect.y + 1) -| offset[1];
    const bottom = @min(screen.height, (rect.y + rect.height - 1) -| offset[1]);
    if (focused) screen.cursor_vis = false;
    if (left >= right or top >= bottom) return;
    const rows = [_][]const u8{
        switch (reason) {
            .detached => "Detached",
            .ended => "Session ended",
            .local_shell => "Local shell",
            .unavailable => "Session unavailable",
        },
        if (reason == .detached or reason == .unavailable) "Enter: reconnect" else if (read_only) "Read-only workspace" else "Enter: new shell",
        if (read_only) "Take over in picker" else if (reason == .ended) "S: select" else "S: select  N: shell",
    };
    const first = top + (bottom -| (top + rows.len)) / 2;
    for (top..bottom) |y| {
        const start = y * screen.width;
        @memset(screen.buf[start + left .. start + right], .{});
        if (y < first or y >= first + rows.len) continue;
        const line = rows[y - first][0..@min(right - left, rows[y - first].len)];
        text(screen, @intCast(left + (right - left - line.len) / 2), @intCast(y), line, .{ .bold = y == first, .dim = y != first });
    }
}

pub const Picker = struct {
    pub const Tab = enum { workspaces, sessions };
    pub const Action = enum { waiting, cancel, open, down, takeover, leave };
    const Selection = struct { tab: Tab, index: usize, size: sys.Size };
    allocator: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    root: ?config.Config,
    tiles: std.ArrayList(Tile) = .empty,
    preview: ?Selection = null,
    workspaces: []const store.Entry,
    sessions: []const identity.Live,
    tab: Tab,
    selected: usize = 0,
    first: usize = 0,
    current: []const u8,
    replace: bool,
    last_click: ?struct { index: usize, time: i64 } = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, current: []const u8, tab: Tab, replace: bool) !Picker {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        const workspaces = try store.list(memory, io);
        var root = try config.Config.openExisting(allocator, io);
        errdefer if (root) |*directory| directory.deinit();
        const names = if (root) |*directory| try identity.listLive(memory, io, directory) else &.{};
        var result: Picker = .{ .allocator = allocator, .io = io, .arena = arena, .root = root, .workspaces = workspaces, .sessions = names, .tab = tab, .current = current, .replace = replace };
        result.reset();
        return result;
    }

    pub fn deinit(self: *Picker) void {
        for (self.tiles.items) |*tile| tile.disconnect();
        self.tiles.deinit(self.allocator);
        if (self.root) |*root| root.deinit();
        self.arena.deinit();
    }

    pub fn pollCount(self: *const Picker) usize {
        return self.tiles.items.len;
    }

    pub fn preparePoll(self: *const Picker, events: []sys.c.struct_pollfd, deadline: *sys.Deadline) void {
        for (self.tiles.items, events) |*tile, *event| event.* = tile.pollEvent(deadline);
    }

    pub fn processPoll(self: *Picker, events: []const sys.c.struct_pollfd, now: i64) bool {
        var dirty = false;
        for (self.tiles.items, events) |*tile, event| if (tile.process(event, now)) {
            dirty = true;
        };
        return dirty;
    }

    fn reset(self: *Picker) void {
        self.first = 0;
        self.selected = 0;
        self.last_click = null;
        if (self.tab == .workspaces) for (self.workspaces, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.name, self.current)) self.selected = index;
        };
    }

    fn count(self: *const Picker) usize {
        return if (self.tab == .workspaces) self.workspaces.len else self.sessions.len;
    }

    fn nameAt(self: *const Picker, index: usize) []const u8 {
        return if (self.tab == .workspaces) self.workspaces[index].name else self.sessions[index].name;
    }

    pub fn name(self: *const Picker) []const u8 {
        return self.nameAt(self.selected);
    }

    fn height(self: *const Picker, rows: u16) u16 {
        return @intCast(@min(self.count(), @max(1, rows / 3), rows -| 2));
    }

    pub fn input(self: *Picker, event: vaxis.Event, rows: u16) !Action {
        if (event == .mouse) {
            const mouse = event.mouse;
            if (mouse.button == .wheel_up) self.selected -|= 1;
            if (mouse.button == .wheel_down) self.selected = @min(self.selected + 1, self.count() -| 1);
            if (mouse.type == .press and mouse.button == .left and mouse.row >= 1 and mouse.row <= self.height(rows)) {
                self.selected = @min(self.first + @as(usize, @intCast(mouse.row - 1)), self.count() - 1);
                const now = try sys.monotonicMilliseconds();
                if (self.last_click) |previous| if (previous.index == self.selected and now - previous.time < 400) return .open;
                self.last_click = .{ .index = self.selected, .time = now };
            }
            return .waiting;
        }
        if (event != .key_press) return .waiting;
        const key = event.key_press;
        self.last_click = null;
        if (key.matchExact(vaxis.Key.escape, .{}) or key.matchExact('q', .{}) or key.matchExact('c', .{ .ctrl = true })) return .cancel;
        if (key.matchExact(vaxis.Key.left, .{}) or key.matchExact(vaxis.Key.right, .{}) or key.matchExact(vaxis.Key.tab, .{})) {
            self.tab = if (self.tab == .workspaces) .sessions else .workspaces;
            self.reset();
        }
        if (key.matchExact('l', .{}) and self.tab == .workspaces) return .leave;
        if (self.count() == 0) return .waiting;
        if (key.matchExact(vaxis.Key.up, .{}) or key.matchExact('k', .{})) self.selected -|= 1;
        if (key.matchExact(vaxis.Key.down, .{}) or key.matchExact('j', .{})) self.selected = @min(self.selected + 1, self.count() - 1);
        if (key.matchExact(vaxis.Key.enter, .{}) or key.matchExact(vaxis.Key.kp_enter, .{}) or key.matchExact(' ', .{})) return .open;
        if (self.tab == .workspaces and key.matchExact('t', .{})) return .takeover;
        if (self.tab == .sessions and key.matchExact('d', .{}) and !self.replace) return .down;
        return .waiting;
    }

    fn appendTile(self: *Picker, rect: render.Rect, pane: store.Pane, focused: bool) !void {
        if (rect.width < 5 or rect.height < 3) return;
        const tile = try self.tiles.addOne(self.allocator);
        tile.* = .{ .rect = rect, .title = if (pane.session_id == null) "shell" else pane.session, .focused = focused, .local_shell = pane.session_id == null };
        if (pane.session_id == null) return;
        if (self.root) |*root| tile.connect(self.allocator, self.io, root, pane.session_id);
    }

    fn preparePreview(self: *Picker, size: sys.Size) !void {
        const selection: Selection = .{ .tab = self.tab, .index = self.selected, .size = size };
        if (self.preview) |previous| if (std.meta.eql(previous, selection)) return;
        for (self.tiles.items) |*tile| tile.disconnect();
        self.tiles.clearRetainingCapacity();
        self.preview = selection;
        if (self.count() == 0) return;
        const top = self.height(size.rows) + 1;
        const available = size.rows -| (top + 1);
        if (self.tab == .sessions) {
            return self.appendTile(.{ .y = top, .width = size.cols, .height = available }, .{ .number = 0, .session = self.name(), .session_id = &self.sessions[self.selected].id }, true);
        }
        const snapshot = self.workspaces[self.selected].snapshot orelse return;
        const extent = snapshot.geometry.extent;
        for (snapshot.panes, snapshot.geometry.boxes) |pane, box| {
            const x: u16 = @intCast(@as(u32, box[0]) * size.cols / extent[0]);
            const y: u16 = @intCast(@as(u32, box[1]) * available / extent[1]);
            const width: u16 = @intCast(@as(u32, box[2]) * size.cols / extent[0] - x);
            const height_box: u16 = @intCast(@as(u32, box[3]) * available / extent[1] - y);
            try self.appendTile(.{ .x = x, .y = top + y, .width = width, .height = height_box }, pane, pane.number == snapshot.focus);
        }
    }

    pub fn draw(self: *Picker, screen: *vaxis.Screen, color: vaxis.Color) !void {
        screen.clear();
        screen.cursor_vis = false;
        const ws = self.tab == .workspaces;
        text(screen, 0, 0, "Workspaces", .{ .fg = if (ws) color else .default, .bold = ws });
        text(screen, 14, 0, "Sessions", .{ .fg = if (!ws) color else .default, .bold = !ws });
        const rows = self.height(screen.height);
        self.first = @min(self.first, self.selected, self.count() - rows);
        if (rows > 0 and self.selected >= self.first + rows) self.first = self.selected + 1 - rows;
        for (0..rows) |i| {
            const index = self.first + i;
            const row: u16 = @intCast(i + 1);
            const item = self.nameAt(index);
            const style: vaxis.Style = .{ .reverse = index == self.selected, .bold = index == self.selected };
            text(screen, 0, row, if (ws and std.mem.eql(u8, self.current, item)) "* " else "  ", style);
            text(screen, 2, row, item, style);
        }
        if (self.count() == 0) text(screen, 0, 1, "No entries.", .{ .dim = true });
        try self.preparePreview(.{ .cols = screen.width, .rows = screen.height });
        if (ws and self.count() != 0 and self.workspaces[self.selected].snapshot == null) text(screen, 0, rows + 1, "Layout unavailable", .{ .dim = true });
        for (self.tiles.items) |*tile| try tile.draw(screen, color);
        screen.cursor_vis = false;
        const help = if (ws) "Enter: open  T: take over  L: leave  Tab: sessions  Esc: cancel" else if (self.replace) "Enter: connect  Tab: workspaces  Esc: cancel" else "Enter: split right  D: split down  Tab: workspaces  Esc: cancel";
        text(screen, 0, screen.height - 1, help, .{ .dim = true });
    }
};
