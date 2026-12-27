const std = @import("std");
const vaxis = @import("vaxis");
const vt = @import("ghostty-vt");

pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    width: u16,
    height: u16,

    pub fn contains(self: Rect, x: i32, y: i32) bool {
        return x >= self.x and y >= self.y and x < @as(u32, self.x) + self.width and y < @as(u32, self.y) + self.height;
    }
};

fn color(value: vt.Style.Color, palette: *const vt.color.Palette, default: ?vt.color.RGB) vaxis.Color {
    const rgb = switch (value) {
        .none => default orelse return .default,
        .palette => |index| if (std.meta.eql(palette[index], vt.color.default[index])) return .{ .index = index } else palette[index],
        .rgb => |rgb| rgb,
    };
    return .{ .rgb = .{ rgb.r, rgb.g, rgb.b } };
}

pub const State = struct {
    const Link = struct { first: usize, end: usize, uri: [2]usize, params: [2]usize };
    const Row = struct {
        id: ?vt.RenderState.Row.Id = null,
        bytes: std.ArrayList(u8) = .empty,
        links: std.ArrayList(Link) = .empty,

        fn deinit(self: *Row, allocator: std.mem.Allocator) void {
            self.bytes.deinit(allocator);
            self.links.deinit(allocator);
        }
    };

    render: vt.RenderState = .empty,
    rows: std.ArrayList(Row) = .empty,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.render.deinit(allocator);
        for (self.rows.items) |*row| row.deinit(allocator);
        self.rows.deinit(allocator);
    }

    pub fn update(self: *State, allocator: std.mem.Allocator, term: *vt.Terminal) !void {
        try self.render.update(allocator, term);
        while (self.rows.items.len > self.render.row_data.len) {
            var row = self.rows.pop().?;
            row.deinit(allocator);
        }
        while (self.rows.items.len < self.render.row_data.len) try self.rows.append(allocator, .{});
        for (self.rows.items, 0..) |*row, y| {
            const source = self.render.row_data.get(y);
            const id = source.id();
            if (self.render.dirty != .full and !source.dirty and row.id != null and row.id.?.eql(id)) continue;
            defer row.id = id;
            row.bytes.clearRetainingCapacity();
            row.links.clearRetainingCapacity();
            if (!source.raw.hyperlink) continue;
            // Ghostty 的绘制状态不保存链接内容，在终端页面变化之前复制链接。
            const page = source.pin.node.page();
            var previous: ?u16 = null;
            for (source.pin.cells(.all), 0..) |*cell, x| {
                const link_id = if (cell.hyperlink) page.lookupHyperlink(cell).? else null;
                defer previous = link_id;
                const current = link_id orelse continue;
                if (previous == current) {
                    row.links.items[row.links.items.len - 1].end = x + 1;
                    continue;
                }
                const entry = page.hyperlink_set.get(page.memory, current);
                const uri_start = row.bytes.items.len;
                try row.bytes.appendSlice(allocator, entry.uri.slice(page.memory));
                const uri_end = row.bytes.items.len;
                if (entry.id == .explicit) {
                    try row.bytes.appendSlice(allocator, "id=");
                    try row.bytes.appendSlice(allocator, entry.id.explicit.slice(page.memory));
                }
                try row.links.append(allocator, .{ .first = x, .end = x + 1, .uri = .{ uri_start, uri_end }, .params = .{ uri_end, row.bytes.items.len } });
            }
        }
    }
};

pub const Tint = struct {
    area: Rect,
    rgb: vt.color.RGB,
    opacity: u8,

    fn blend(self: Tint, base: u8, accent: u8) u8 {
        return @intCast((@as(u16, base) * (100 - self.opacity) + @as(u16, accent) * self.opacity + 50) / 100);
    }

    fn paintRow(self: Tint, screen: *vaxis.Screen, offset: [2]u16, y: usize, palette: *const vt.color.Palette) void {
        if (y < self.area.y or y >= self.area.y + self.area.height or y < offset[1] or y - offset[1] >= screen.height) return;
        const start = (y - offset[1]) * screen.width;
        const left = @min(screen.width, self.area.x -| offset[0]);
        const right = @min(screen.width, (self.area.x + self.area.width) -| offset[0]);
        for (screen.buf[start + left .. start + right]) |*cell| {
            // 反色字符的前景色实际显示在背景上。
            const bg = if (cell.style.reverse) &cell.style.fg else &cell.style.bg;
            const base: vt.color.RGB = switch (bg.*) {
                // 程序指定的前景色和背景色已写入单元格。恢复默认颜色后使用终端初始值。
                .default => if (cell.style.reverse) vt.RenderState.empty.colors.foreground else vt.RenderState.empty.colors.background,
                .index => |index| palette[index],
                .rgb => |rgb| .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] },
            };
            bg.* = .{ .rgb = .{ self.blend(base.r, self.rgb.r), self.blend(base.g, self.rgb.g), self.blend(base.b, self.rgb.b) } };
        }
    }
};

pub const Cache = struct {
    const Row = struct {
        text: std.ArrayList(u8) = .empty,
        id: ?vt.RenderState.Row.Id = null,
    };

    rows: std.ArrayList(Row) = .empty,
    columns: usize = 0,
    rect: ?Rect = null,
    foreground: ?vt.color.RGB = null,
    background: ?vt.color.RGB = null,
    reverse: bool = false,
    title: [128]u8 = undefined,
    title_len: usize = 0,
    selected: bool = false,
    zoomed: bool = false,
    previewed: bool = false,
    tint: ?Tint = null,
    border_color: vaxis.Color = .default,

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator) void {
        for (self.rows.items) |*row| row.text.deinit(allocator);
        self.rows.deinit(allocator);
    }

    pub fn setTint(self: *Cache, tint: ?Tint) void {
        if (std.meta.eql(self.tint, tint)) return;
        // 预览区域变化时从终端内容重新绘制，避免在已有的颜色上重复混合。
        self.tint = tint;
        for (self.rows.items) |*row| row.id = null;
    }

    // 绘制新布局前清空移动过的窗格，避免旧边框留在间距内。
    pub fn clearMoved(self: *Cache, screen: *vaxis.Screen, rect: Rect, offset: [2]u16) void {
        const old = self.rect orelse return;
        if (std.meta.eql(old, rect)) return;
        self.rect = null;
        const left = @min(screen.width, old.x -| offset[0]);
        const right = @min(screen.width, (old.x + old.width) -| offset[0]);
        const bottom = @min(screen.height, (old.y + old.height) -| offset[1]);
        for (@min(bottom, old.y -| offset[1])..bottom) |y| {
            const start = y * screen.width;
            @memset(screen.buf[start + left .. start + right], .{});
        }
    }
};

pub fn drawBorder(screen: *vaxis.Screen, rect: Rect, offset: [2]u16, selected: bool, zoomed: bool, focused_border_color: vaxis.Color, title: []const u8) void {
    const border: vaxis.Style = .{ .fg = if (selected) focused_border_color else .{ .index = 8 }, .bold = selected };
    const horizontal: []const u8 = if (zoomed) "═" else "─";
    const vertical: []const u8 = if (zoomed) "║" else "│";
    for (0..rect.width) |x| {
        put(screen, @as(i32, rect.x) + @as(i32, @intCast(x)) - offset[0], @as(i32, rect.y) - offset[1], .{ .char = .{ .grapheme = horizontal }, .style = border });
        put(screen, @as(i32, rect.x) + @as(i32, @intCast(x)) - offset[0], @as(i32, rect.y) + rect.height - 1 - offset[1], .{ .char = .{ .grapheme = horizontal }, .style = border });
    }
    for (0..rect.height) |y| {
        put(screen, @as(i32, rect.x) - offset[0], @as(i32, rect.y) + @as(i32, @intCast(y)) - offset[1], .{ .char = .{ .grapheme = vertical }, .style = border });
        put(screen, @as(i32, rect.x) + rect.width - 1 - offset[0], @as(i32, rect.y) + @as(i32, @intCast(y)) - offset[1], .{ .char = .{ .grapheme = vertical }, .style = border });
    }
    const corners: [4][]const u8 = if (zoomed) .{ "╔", "╗", "╚", "╝" } else .{ "┌", "┐", "└", "┘" };
    for (corners, 0..) |grapheme, i| put(screen, @as(i32, rect.x) + (if (i % 2 == 0) @as(i32, 0) else rect.width - 1) - offset[0], @as(i32, rect.y) + (if (i < 2) @as(i32, 0) else rect.height - 1) - offset[1], .{ .char = .{ .grapheme = grapheme }, .style = border });
    drawTitle(screen, rect, offset, title, border);
}

pub fn drawTitle(screen: *vaxis.Screen, rect: Rect, offset: [2]u16, title: []const u8, style: vaxis.Style) void {
    for (title[0..@min(title.len, rect.width - 4)], 0..) |_, i| put(screen, @as(i32, rect.x) + 2 + @as(i32, @intCast(i)) - offset[0], @as(i32, rect.y) - offset[1], .{ .char = .{ .grapheme = title[i..][0..1] }, .style = style });
}

pub fn badgeStyle(background: vt.color.RGB) vaxis.Style {
    const black = background.contrast(.{ .r = 0, .g = 0, .b = 0 });
    const white = background.contrast(.{ .r = 255, .g = 255, .b = 255 });
    return .{
        .fg = .{ .rgb = if (black >= white) .{ 0, 0, 0 } else .{ 255, 255, 255 } },
        .bg = .{ .rgb = .{ background.r, background.g, background.b } },
        .bold = true,
    };
}

// 在边框上绘制单列字符的提示，保留程序内容和原有标题。
pub fn drawMove(cache: *Cache, screen: *vaxis.Screen, rect: Rect, offset: [2]u16, accent: vt.color.RGB, label: []const u8, compact: []const u8) !void {
    const badge = badgeStyle(accent);
    const title = cache.title[0..cache.title_len];
    drawBorder(screen, rect, offset, true, true, badge.bg, title);
    drawTitle(screen, rect, offset, title, badge);
    cache.previewed = true;
    screen.cursor_vis = false;

    const left = @min(screen.width, (rect.x + 1) -| offset[0]);
    const right = @min(screen.width, (rect.x + rect.width - 1) -| offset[0]);
    const available = right - left;
    const text = if (try std.unicode.utf8CountCodepoints(label) <= available) label else compact;
    const width = try std.unicode.utf8CountCodepoints(text);
    if (width > available) return;
    const bottom = @as(i32, rect.y) + rect.height - 1 - offset[1];
    const y = if (bottom < screen.height) bottom else @as(i32, rect.y) - offset[1];
    var x: i32 = @intCast(left + (available - width) / 2);
    var chars = (try std.unicode.Utf8View.init(text)).iterator();
    while (chars.nextCodepointSlice()) |char| : (x += 1) {
        put(screen, x, y, .{ .char = .{ .grapheme = char }, .style = badge });
    }
}

fn clearRow(screen: *vaxis.Screen, rect: Rect, offset: [2]u16, y: usize) void {
    const sy = @as(i32, rect.y) + 1 + @as(i32, @intCast(y)) - offset[1];
    for (0..rect.width - 2) |x| put(screen, @as(i32, rect.x) + 1 + @as(i32, @intCast(x)) - offset[0], sy, .{});
}

fn codepoint(text: *std.ArrayList(u8), cp: u21) !void {
    var bytes: [4]u8 = undefined;
    const len = try std.unicode.utf8Encode(if (cp == 0) ' ' else cp, &bytes);
    text.appendSliceAssumeCapacity(bytes[0..len]);
}

const ascii_bytes: [128]u8 = blk: {
    var bytes: [128]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @intCast(i);
    bytes[0] = ' ';
    break :blk bytes;
};

pub fn draw(allocator: std.mem.Allocator, cache: *Cache, screen: *vaxis.Screen, term: *vt.Terminal, snapshot: *State, rect: Rect, offset: [2]u16, selected: bool, zoomed: bool, focused_border_color: vaxis.Color, title: []const u8, screen_cleared: bool) !void {
    const state = &snapshot.render;
    const foreground = term.colors.foreground.get();
    const background = term.colors.background.get();
    const reverse = term.modes.get(.reverse_colors);
    const plain_style: vaxis.Style = .{
        .fg = if (foreground) |rgb| .{ .rgb = .{ rgb.r, rgb.g, rgb.b } } else .default,
        .bg = if (background) |rgb| .{ .rgb = .{ rgb.r, rgb.g, rgb.b } } else .default,
        .reverse = reverse,
    };
    const cleared = screen_cleared or cache.rect == null;
    cache.rect = rect;
    const full = cleared or state.dirty == .full or cache.rows.items.len != state.row_data.len or cache.columns != state.cols or
        !std.meta.eql(cache.foreground, foreground) or !std.meta.eql(cache.background, background) or cache.reverse != reverse;
    if (full and !cleared) for (0..rect.height - 2) |y| clearRow(screen, rect, offset, y);
    if (full or cache.previewed or cache.selected != selected or cache.zoomed != zoomed or !std.meta.eql(cache.border_color, focused_border_color) or !std.mem.eql(u8, cache.title[0..cache.title_len], title)) {
        cache.previewed = false;
        @memcpy(cache.title[0..title.len], title);
        cache.title_len = title.len;
        cache.selected = selected;
        cache.zoomed = zoomed;
        cache.border_color = focused_border_color;
        drawBorder(screen, rect, offset, selected, zoomed, focused_border_color, cache.title[0..cache.title_len]);
    }
    while (cache.rows.items.len > state.row_data.len) {
        var row = cache.rows.pop().?;
        row.text.deinit(allocator);
    }
    while (cache.rows.items.len < state.row_data.len) try cache.rows.append(allocator, .{});
    for (cache.rows.items, 0..) |*row, y| {
        if (y >= rect.height - 2) break;
        const source = state.row_data.get(y);
        const id = source.id();
        if (!full and !source.dirty and row.id != null and row.id.?.eql(id)) continue;
        if (!full) clearRow(screen, rect, offset, y);
        const cells = source.cells;
        var visible = @min(cells.len, rect.width - 2);
        const raw = cells.items(.raw);
        // 拖动期间保留上一帧的完整字符，避免宽字符或光标覆盖新的边框。
        if (visible > 0 and raw[visible - 1].wide == .wide) visible -= 1;
        // 行已经清空，默认颜色下无需再写入行尾的空白单元。
        if (foreground == null and background == null and !reverse and source.selection == null) {
            while (visible > 0 and raw[visible - 1].isZero()) visible -= 1;
        }
        var capacity: usize = 0;
        for (raw[0..visible], 0..) |cell, x| {
            if (cell.content_tag == .codepoint_grapheme) {
                capacity += (cells.items(.grapheme)[x].len + 1) * 4;
            } else if (cell.codepoint() >= ascii_bytes.len) capacity += 4;
        }
        row.text.clearRetainingCapacity();
        try row.text.ensureTotalCapacity(allocator, capacity);
        const links = snapshot.rows.items[y];
        var link_index: usize = 0;
        for (raw[0..visible], 0..) |raw_cell, x| {
            if (raw_cell.wide == .spacer_tail or raw_cell.wide == .spacer_head) continue;
            const cp = raw_cell.codepoint();
            const sx = @as(i32, rect.x) + 1 + @as(i32, @intCast(x)) - offset[0];
            const sy = @as(i32, rect.y) + 1 + @as(i32, @intCast(y)) - offset[1];
            if (raw_cell.content_tag == .codepoint and raw_cell.style_id == 0 and raw_cell.wide == .narrow and
                cp < ascii_bytes.len and source.selection == null and links.links.items.len == 0)
            {
                put(screen, sx, sy, .{ .char = .{ .grapheme = ascii_bytes[cp..][0..1] }, .style = plain_style });
                continue;
            }
            const cell = cells.get(x);
            const bytes = if (cp < ascii_bytes.len and cell.raw.content_tag != .codepoint_grapheme) ascii_bytes[cp..][0..1] else blk: {
                const start = row.text.items.len;
                try codepoint(&row.text, cp);
                if (cell.raw.content_tag == .codepoint_grapheme) for (cell.grapheme) |extra| try codepoint(&row.text, extra);
                break :blk row.text.items[start..];
            };
            var style: vt.Style = if (cell.raw.style_id == 0) .{} else cell.style;
            switch (cell.raw.content_tag) {
                .bg_color_palette => style.bg_color = .{ .palette = cell.raw.content.color_palette.data },
                .bg_color_rgb => style.bg_color = .{ .rgb = .{ .r = cell.raw.content.color_rgb.r, .g = cell.raw.content.color_rgb.g, .b = cell.raw.content.color_rgb.b } },
                else => {},
            }
            const width: u8 = if (cell.raw.wide == .wide) 2 else 1;
            const highlighted = if (source.selection) |range| x >= range[0] and x <= range[1] else false;
            while (link_index < links.links.items.len and links.links.items[link_index].end <= x) link_index += 1;
            const link: vaxis.Cell.Hyperlink = if (link_index < links.links.items.len and links.links.items[link_index].first <= x) blk: {
                const range = links.links.items[link_index];
                break :blk .{ .uri = links.bytes.items[range.uri[0]..range.uri[1]], .params = links.bytes.items[range.params[0]..range.params[1]] };
            } else .{};
            const value: vaxis.Cell = .{
                .char = .{ .grapheme = bytes, .width = width },
                .link = link,
                .style = .{
                    .fg = color(style.fg_color, &state.colors.palette, foreground),
                    .bg = color(style.bg_color, &state.colors.palette, background),
                    .ul = color(style.underline_color, &state.colors.palette, null),
                    .bold = style.flags.bold,
                    .dim = style.flags.faint,
                    .italic = style.flags.italic,
                    .blink = style.flags.blink,
                    .reverse = (style.flags.inverse != reverse) != highlighted,
                    .invisible = style.flags.invisible,
                    .strikethrough = style.flags.strikethrough,
                    .ul_style = switch (style.flags.underline) {
                        .none => .off,
                        .single => .single,
                        .double => .double,
                        .curly => .curly,
                        .dotted => .dotted,
                        .dashed => .dashed,
                    },
                },
            };
            put(screen, sx, sy, value);
        }
        if (cache.tint) |tint| tint.paintRow(screen, offset, rect.y + 1 + y, &state.colors.palette);
        row.id = id;
    }
    cache.columns = state.cols;
    cache.foreground = foreground;
    cache.background = background;
    cache.reverse = reverse;
    state.clean();
    if (selected) {
        screen.cursor_vis = false;
        if (state.cursor.viewport) |cursor| {
            const x = @as(i32, rect.x) + 1 + cursor.x - offset[0];
            const y = @as(i32, rect.y) + 1 + cursor.y - offset[1];
            if (cursor.x < rect.width - 2 and cursor.y < rect.height - 2 and x >= 0 and y >= 0 and x < screen.width and y < screen.height) {
                screen.cursor = .{ .col = @intCast(x), .row = @intCast(y) };
                screen.cursor_vis = state.cursor.visible;
                screen.cursor_shape = switch (state.cursor.visual_style) {
                    .block, .block_hollow => if (state.cursor.blinking) .block_blink else .block,
                    .underline => if (state.cursor.blinking) .underline_blink else .underline,
                    .bar => if (state.cursor.blinking) .beam_blink else .beam,
                };
            }
        }
    }
}

fn put(screen: *vaxis.Screen, x: i32, y: i32, cell: vaxis.Cell) void {
    if (x < 0 or y < 0 or x >= screen.width or y >= screen.height) return;
    if (cell.char.width == 2 and x + 1 >= screen.width) return;
    screen.writeCell(@intCast(x), @intCast(y), cell);
}

test "pane rendering preserves backgrounds and updates borders" {
    const allocator = std.testing.allocator;
    var term = try vt.Terminal.init(std.testing.io, allocator, .{ .cols = 48, .rows = 28 });
    defer term.deinit(allocator);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("\x1b[?1049h\x1b[44m\x1b[2J\x1b[H\x1b[1;33mPANE_APPLICATION\x1b[0m");
    var state: State = .{};
    defer state.deinit(allocator);
    var screen = try vaxis.Screen.init(allocator, .{ .cols = 100, .rows = 30, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(allocator);
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    try state.update(allocator, &term);
    try draw(allocator, &cache, &screen, &term, &state, .{ .x = 50, .width = 50, .height = 30 }, .{ 0, 0 }, true, false, .{ .index = 6 }, "test", true);
    try std.testing.expectEqual(vaxis.Color{ .index = 4 }, screen.readCell(52, 2).?.style.bg);
    try std.testing.expectEqualStrings("A", screen.readCell(52, 1).?.char.grapheme);
    const selected: vaxis.Color = .{ .rgb = .{ 0x33, 0xaa, 0xff } };
    try draw(allocator, &cache, &screen, &term, &state, .{ .x = 50, .width = 50, .height = 30 }, .{ 0, 0 }, true, false, selected, "test", false);
    for ([_][2]u16{ .{ 50, 0 }, .{ 52, 0 }, .{ 99, 29 } }) |position| {
        const style = screen.readCell(position[0], position[1]).?.style;
        try std.testing.expectEqual(selected, style.fg);
        try std.testing.expect(style.bold);
    }
    for ([_]bool{ true, false, true, false }) |zoomed| {
        try draw(allocator, &cache, &screen, &term, &state, .{ .x = 50, .width = 50, .height = 30 }, .{ 0, 0 }, true, zoomed, selected, "test", false);
        const expected: [6][]const u8 = if (zoomed) .{ "╔", "╗", "╚", "╝", "═", "║" } else .{ "┌", "┐", "└", "┘", "─", "│" };
        for ([_][2]u16{ .{ 50, 0 }, .{ 99, 0 }, .{ 50, 29 }, .{ 99, 29 }, .{ 51, 29 }, .{ 50, 1 } }, expected) |position, grapheme| {
            const cell = screen.readCell(position[0], position[1]).?;
            try std.testing.expectEqualStrings(grapheme, cell.char.grapheme);
            try std.testing.expectEqual(selected, cell.style.fg);
            try std.testing.expect(cell.style.bold);
        }
        try std.testing.expectEqual(vaxis.Color{ .index = 4 }, screen.readCell(52, 2).?.style.bg);
        try std.testing.expectEqualStrings("A", screen.readCell(52, 1).?.char.grapheme);
    }
    try draw(allocator, &cache, &screen, &term, &state, .{ .x = 50, .width = 50, .height = 30 }, .{ 0, 0 }, false, false, selected, "test", false);
    try std.testing.expectEqual(vaxis.Color{ .index = 8 }, screen.readCell(50, 0).?.style.fg);
    try std.testing.expect(!screen.readCell(50, 0).?.style.bold);
}

test "preview blends visible backgrounds once across incremental updates and restores application colors" {
    const allocator = std.testing.allocator;
    var term = try vt.Terminal.init(std.testing.io, allocator, .{ .cols = 13, .rows = 5 });
    defer term.deinit(allocator);
    var stream = term.vtStream();
    defer stream.deinit();
    var state: State = .{};
    defer state.deinit(allocator);
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    var screen = try vaxis.Screen.init(allocator, .{ .cols = 10, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(allocator);
    const rect: Rect = .{ .width = 15, .height = 7 };
    const offset = [2]u16{ 2, 1 };
    const tint: Tint = .{
        .area = .{ .x = 1, .y = 1, .width = 13, .height = 5 },
        .rgb = .{ .r = 110, .g = 80, .b = 50 },
        .opacity = 50,
    };
    stream.nextSlice("\x1b[1;2H\x1b[48;2;10;20;30mA\x1b[48;5;196mB\x1b[0;7;38;2;30;60;90;48;2;1;2;3mC\x1b[0m界");
    for (0..8) |i| {
        stream.nextSlice(if (i % 2 == 0) "\x1b[2;3HX" else "\x1b[2;3HY");
        try state.update(allocator, &term);
        cache.setTint(tint);
        try draw(allocator, &cache, &screen, &term, &state, rect, offset, false, false, .default, "test", i == 0);
        try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 60, 50, 40 } }, screen.readCell(0, 0).?.style.bg);
        try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 183, 40, 25 } }, screen.readCell(1, 0).?.style.bg);
        const inverse = screen.readCell(2, 0).?.style;
        try std.testing.expect(inverse.reverse);
        try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 70, 70, 70 } }, inverse.fg);
        try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 1, 2, 3 } }, inverse.bg);
        try std.testing.expectEqualStrings("界", screen.readCell(3, 0).?.char.grapheme);
        try std.testing.expectEqualStrings(if (i % 2 == 0) "X" else "Y", screen.readCell(1, 1).?.char.grapheme);
        for ([_][2]u16{ .{ 3, 0 }, .{ 1, 1 }, .{ 9, 3 } }) |pos| {
            try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 55, 40, 25 } }, screen.readCell(pos[0], pos[1]).?.style.bg);
        }
    }
    cache.setTint(null);
    try draw(allocator, &cache, &screen, &term, &state, rect, offset, false, false, .default, "test", false);
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 10, 20, 30 } }, screen.readCell(0, 0).?.style.bg);
    try std.testing.expectEqual(vaxis.Color{ .index = 196 }, screen.readCell(1, 0).?.style.bg);
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 30, 60, 90 } }, screen.readCell(2, 0).?.style.fg);
    try std.testing.expectEqual(vaxis.Color.default, screen.readCell(9, 3).?.style.bg);
}

test "pane rendering retains text through partial updates and clears wide cells" {
    const allocator = std.testing.allocator;
    var term = try vt.Terminal.init(std.testing.io, allocator, .{ .cols = 12, .rows = 4 });
    defer term.deinit(allocator);
    var stream = term.vtStream();
    defer stream.deinit();
    var state: State = .{};
    defer state.deinit(allocator);
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    var screen = try vaxis.Screen.init(allocator, .{ .cols = 14, .rows = 6, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(allocator);
    const rect: Rect = .{ .width = 14, .height = 6 };
    stream.nextSlice("\x1b[H中文e\xcc\x81\x1b[2;1HSTABLE");
    try state.update(allocator, &term);
    try draw(allocator, &cache, &screen, &term, &state, rect, .{ 0, 0 }, true, false, .{ .index = 6 }, "test", true);
    try std.testing.expectEqualStrings("中", screen.readCell(1, 1).?.char.grapheme);
    try std.testing.expectEqualStrings("文", screen.readCell(3, 1).?.char.grapheme);
    try std.testing.expectEqualStrings("e\xcc\x81", screen.readCell(5, 1).?.char.grapheme);
    for (0..50) |iteration| {
        stream.nextSlice(if (iteration % 2 == 0) "\x1b[HA\x1b[K" else "\x1b[H界\x1b[K");
        try state.update(allocator, &term);
        try draw(allocator, &cache, &screen, &term, &state, rect, .{ 0, 0 }, true, false, .{ .index = 6 }, "test", false);
        try std.testing.expectEqualStrings(if (iteration % 2 == 0) "A" else "界", screen.readCell(1, 1).?.char.grapheme);
        try std.testing.expectEqualStrings(" ", screen.readCell(2, 1).?.char.grapheme);
        try std.testing.expectEqualStrings(" ", screen.readCell(5, 1).?.char.grapheme);
        for ("STABLE", 1..) |_, x| try std.testing.expectEqualStrings("STABLE"[x - 1 .. x], screen.readCell(@intCast(x), 2).?.char.grapheme);
    }
    stream.nextSlice("\x1b[?5h");
    try state.update(allocator, &term);
    try draw(allocator, &cache, &screen, &term, &state, rect, .{ 0, 0 }, true, false, .{ .index = 6 }, "test", false);
    try std.testing.expect(screen.readCell(1, 2).?.style.reverse);
    try term.resize(allocator, .{ .cols = 6, .rows = 4 });
    try state.update(allocator, &term);
    screen.clear();
    try draw(allocator, &cache, &screen, &term, &state, .{ .x = 6, .width = 8, .height = 6 }, .{ 0, 0 }, true, false, .{ .index = 6 }, "test", true);
    try std.testing.expectEqualStrings("界", screen.readCell(7, 1).?.char.grapheme);
    try std.testing.expectEqualStrings(" ", screen.readCell(1, 1).?.char.grapheme);
}

test "dragging clips wide characters and the cursor and clears old borders before reflow" {
    const allocator = std.testing.allocator;
    var term = try vt.Terminal.init(std.testing.io, allocator, .{ .cols = 14, .rows = 4 });
    defer term.deinit(allocator);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("123456789中\x1b[?25h");
    var state: State = .{};
    defer state.deinit(allocator);
    try state.update(allocator, &term);
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    var screen = try vaxis.Screen.init(allocator, .{ .cols = 16, .rows = 6, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(allocator);
    const wide: Rect = .{ .width = 16, .height = 6 };
    const narrow: Rect = .{ .width = 12, .height = 6 };
    for ([_]Rect{ wide, narrow, wide }) |rect| {
        cache.clearMoved(&screen, rect, .{ 0, 0 });
        try draw(allocator, &cache, &screen, &term, &state, rect, .{ 0, 0 }, true, false, .default, "test", false);
        try std.testing.expectEqualStrings("9", screen.readCell(9, 1).?.char.grapheme);
        try std.testing.expectEqualStrings("│", screen.readCell(rect.width - 1, 1).?.char.grapheme);
        try std.testing.expectEqual(rect.width == wide.width, screen.cursor_vis);
        if (rect.width == wide.width) {
            try std.testing.expectEqualStrings("中", screen.readCell(10, 1).?.char.grapheme);
        } else {
            try std.testing.expectEqualStrings(" ", screen.readCell(10, 1).?.char.grapheme);
            try std.testing.expectEqualStrings(" ", screen.readCell(15, 0).?.char.grapheme);
        }
    }
}

test "pane hyperlinks follow captured text through updates scrolling and resize" {
    const allocator = std.testing.allocator;
    var term = try vt.Terminal.init(std.testing.io, allocator, .{ .cols = 12, .rows = 4 });
    defer term.deinit(allocator);
    var stream = term.vtStream();
    defer stream.deinit();
    var state: State = .{};
    defer state.deinit(allocator);
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    var screen = try vaxis.Screen.init(allocator, .{ .cols = 14, .rows = 6, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(allocator);
    const rect: Rect = .{ .width = 14, .height = 6 };
    stream.nextSlice("\x1b]8;id=first;https://example.com/first\x1b\\中文e\xcc\x81\x1b]8;;\x1b\\ plain");
    try state.update(allocator, &term);
    // 模拟同步绘制暂停期间，终端继续清除页面和输出新内容。
    stream.nextSlice("\x1bcREPLACED");
    try draw(allocator, &cache, &screen, &term, &state, rect, .{ 0, 0 }, true, false, .default, "test", true);
    for ([_]u16{ 1, 3, 5 }) |column| {
        const cell = screen.readCell(column, 1).?;
        try std.testing.expectEqualStrings("https://example.com/first", cell.link.uri);
        try std.testing.expectEqualStrings("id=first", cell.link.params);
    }
    try std.testing.expectEqualStrings("", screen.readCell(6, 1).?.link.uri);
    try state.update(allocator, &term);
    try draw(allocator, &cache, &screen, &term, &state, rect, .{ 0, 0 }, true, false, .default, "test", false);
    try std.testing.expectEqualStrings("", screen.readCell(1, 1).?.link.uri);
    stream.nextSlice("\x1b[H\x1b]8;;https://example.com/second\x07LINK\x1b]8;;\x07\r\n1\r\n2\r\n3\r\n4\r\n5");
    term.scrollViewport(.top);
    try state.update(allocator, &term);
    try draw(allocator, &cache, &screen, &term, &state, rect, .{ 0, 0 }, true, false, .default, "test", false);
    try std.testing.expectEqualStrings("https://example.com/second", screen.readCell(1, 1).?.link.uri);
    try term.resize(allocator, .{ .cols = 6, .rows = 4 });
    term.scrollViewport(.top);
    try state.update(allocator, &term);
    try draw(allocator, &cache, &screen, &term, &state, .{ .width = 8, .height = 6 }, .{ 0, 0 }, true, false, .default, "test", true);
    try std.testing.expectEqualStrings("https://example.com/second", screen.readCell(1, 1).?.link.uri);
}
