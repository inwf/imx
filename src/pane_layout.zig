const std = @import("std");
const Rect = @import("pane_render.zig").Rect;
const Size = @import("sys.zig").Size;

pub const Axis = enum(u1) { right, down };
pub const Point = [2]i32;
pub const minimum = [2]u16{ 12, 5 };
const max_in_line = @max(Size.max_cols / minimum[0], Size.max_rows / minimum[1]);
const axes = [2]usize{ 0, 1 };
const Extent = [2]u16;

// 右侧和下侧的间距计入区间，因而相邻窗格共享同一个坐标。绘制时扣除间距。
const Span = struct {
    start: u16,
    end: u16,

    fn length(self: Span) u16 {
        return self.end - self.start;
    }

    fn contains(self: Span, point: i32) bool {
        return self.start <= point and point < self.end;
    }

    fn overlaps(self: Span, other: Span) bool {
        return self.start < other.end and other.start < self.end;
    }

    fn include(self: *Span, other: Span) void {
        self.start = @min(self.start, other.start);
        self.end = @max(self.end, other.end);
    }
};

const Box = [2]Span;
const Tile = struct {
    box: Box,
    reference: Box,
    before_drag: Box = undefined,
};

const Separator = struct {
    axis: usize,
    position: u16,
    span: Span,

    fn touches(self: Separator, box: Box) bool {
        const side = box[self.axis];
        return (side.start == self.position or side.end == self.position) and self.span.overlaps(box[1 - self.axis]);
    }
};

pub const Drag = struct {
    press: Point,
    lines: [2]?Separator = .{ null, null },
    source: ?usize = null,

    pub fn outer(self: Drag) bool {
        return self.lines[0] == null and self.lines[1] == null;
    }

    fn line(self: Drag, point: Point) Separator {
        const horizontal = @abs(point[0] - self.press[0]) >= @abs(point[1] - self.press[1]);
        return if (horizontal) self.lines[0] orelse self.lines[1].? else self.lines[1] orelse self.lines[0].?;
    }
};

// 坐标按从小到大的顺序映射。每个窗格给两端坐标增加一个最小距离约束。
// 先从右向左计算需要预留的空间，再从左向右确定各条边的实际位置。
const Scale = struct {
    const capacity = @max(Size.max_cols, Size.max_rows) + 255 + 1;
    const none = std.math.maxInt(u16);
    left: [capacity]u16 = @splat(none),
    right: [capacity]u16 = @splat(none),
    positions: [capacity]u16 = undefined,
    extent: u16,

    fn add(self: *Scale, span: Span) void {
        const left = &self.left[span.end];
        if (left.* == none or left.* < span.start) left.* = span.start;
        self.right[span.start] = @min(self.right[span.start], span.end);
    }

    fn required(self: *Scale, distance: u16) u16 {
        var i: usize = self.extent;
        self.positions[i] = 0;
        while (i != 0) {
            i -= 1;
            const end = self.right[i];
            self.positions[i] = self.positions[i + 1];
            if (end != none) self.positions[i] = @max(self.positions[i], self.positions[end] + distance);
        }
        return self.positions[0];
    }

    fn project(self: *Scale, total: u16, distance: u16, old_gap: u16, gap: u16) void {
        self.positions[0] = 0;
        for (1..self.extent) |i| {
            const start = self.left[i];
            const lower = if (start == none) self.positions[i - 1] else @max(self.positions[i - 1], self.positions[start] + distance);
            const upper = total - self.positions[i];
            const target = if (i == self.extent / 2)
                total / 2
            else if (i <= old_gap or self.extent <= old_gap * 2 or total <= gap * 2)
                0
            else
                gap + (i - old_gap) * (total - gap * 2) / (self.extent - old_gap * 2);
            self.positions[i] = @intCast(std.math.clamp(target, lower, upper));
        }
        self.positions[self.extent] = total;
    }

    fn map(self: *const Scale, span: Span, offset: u16) Span {
        return .{ .start = offset + self.positions[span.start], .end = offset + self.positions[span.end] };
    }
};

pub const Layout = struct {
    // 与工作区的窗格列表保持相同的顺序，移动窗格只改变矩形。
    tiles: std.ArrayList(Tile) = .empty,
    extent: Extent,
    gap: Extent,
    reference_extent: Extent,
    reference_gap: Extent,

    pub fn init(allocator: std.mem.Allocator, size: Size, gap: Extent) !Layout {
        const extent = Extent{ @max(size.cols, minimum[0]) + gap[0], @max(size.rows, minimum[1]) + gap[1] };
        const box = Box{ .{ .start = 0, .end = extent[0] }, .{ .start = 0, .end = extent[1] } };
        var self: Layout = .{ .extent = extent, .gap = gap, .reference_extent = extent, .reference_gap = gap };
        try self.tiles.append(allocator, .{ .box = box, .reference = box });
        return self;
    }

    pub fn deinit(self: *Layout, allocator: std.mem.Allocator) void {
        self.tiles.deinit(allocator);
    }

    pub fn canvas(self: *const Layout) Rect {
        return .{ .width = self.extent[0] - self.gap[0], .height = self.extent[1] - self.gap[1] };
    }

    pub fn rect(self: *const Layout, index: usize) Rect {
        const box = self.tiles.items[index].box;
        return .{ .x = box[0].start, .y = box[1].start, .width = box[0].length() - self.gap[0], .height = box[1].length() - self.gap[1] };
    }

    fn remember(self: *Layout, axis: usize) void {
        // 缩小窗口可能让错开的边暂时重合。沿新交点拆开分隔线后，两轴需要共用这个交点。
        const cross = 1 - axis;
        var coordinates: [Scale.capacity]?u16 = @splat(null);
        for (self.tiles.items) |tile| {
            const current = tile.box[cross].start;
            const saved = tile.reference[cross].start;
            if (coordinates[current]) |previous| {
                if (previous != saved) {
                    self.saveAxis(cross);
                    break;
                }
            }
            coordinates[current] = saved;
        }
        self.saveAxis(axis);
    }

    fn saveAxis(self: *Layout, axis: usize) void {
        for (self.tiles.items) |*tile| tile.reference[axis] = tile.box[axis];
        self.reference_extent[axis] = self.extent[axis];
        self.reference_gap[axis] = self.gap[axis];
    }

    pub fn checkGaps(self: *const Layout, gap: Extent) !void {
        var size: Size = undefined;
        for (axes) |axis| {
            var scale: Scale = .{ .extent = self.reference_extent[axis] };
            for (self.tiles.items) |tile| scale.add(tile.reference[axis]);
            const need = scale.required(minimum[axis] + gap[axis]) - gap[axis];
            if (axis == 0) size.cols = need else size.rows = need;
        }
        try size.validate();
    }

    pub fn fit(self: *Layout, size: Size, gap: Extent) void {
        for (axes) |axis| {
            var scale: Scale = .{ .extent = self.reference_extent[axis] };
            for (self.tiles.items) |tile| scale.add(tile.reference[axis]);
            const distance = minimum[axis] + gap[axis];
            const available = if (axis == 0) size.cols else size.rows;
            self.extent[axis] = @max(available + gap[axis], scale.required(distance));
            scale.project(self.extent[axis], distance, self.reference_gap[axis], gap[axis]);
            for (self.tiles.items) |*tile| tile.box[axis] = scale.map(tile.reference[axis], 0);
        }
        self.gap = gap;
    }

    pub fn canSplit(self: *const Layout, index: usize, direction: Axis) bool {
        const axis = @backingInt(direction);
        return self.tiles.items[index].box[axis].length() >= 2 * (minimum[axis] + self.gap[axis]);
    }

    pub fn split(self: *Layout, allocator: std.mem.Allocator, index: usize, direction: Axis) !void {
        const axis = @backingInt(direction);
        const tile = self.tiles.items[index];
        try self.tiles.append(allocator, tile);
        self.divide(index, index, self.tiles.items.len - 1, axis);
        self.remember(axis);
    }

    fn divide(self: *Layout, target: usize, first: usize, second: usize, axis: usize) void {
        const box = self.tiles.items[target].box;
        const middle = box[axis].start + box[axis].length() / 2;
        self.tiles.items[first].box = box;
        self.tiles.items[second].box = box;
        self.tiles.items[first].box[axis].end = middle;
        self.tiles.items[second].box[axis].start = middle;
    }

    // 只有边界重叠的窗格必须一起移动。在十字交点相接的两段可以独立移动。
    fn connected(self: *const Layout, axis: usize, position: u16, span: Span) Separator {
        var line: Separator = .{ .axis = axis, .position = position, .span = span };
        while (true) {
            const previous = line.span;
            for (self.tiles.items) |tile| {
                if (line.touches(tile.box)) line.span.include(tile.box[1 - axis]);
            }
            if (std.meta.eql(previous, line.span)) return line;
        }
    }

    const Limits = struct { low: u16 = 0, high: u16, neighbors: usize = 0 };

    fn limits(self: *const Layout, line: Separator, removed: ?usize) Limits {
        const axis = line.axis;
        const distance = minimum[axis] + self.gap[axis];
        var result: Limits = .{ .high = self.extent[axis] };
        for (self.tiles.items, 0..) |tile, i| {
            if (removed == i or !line.touches(tile.box)) continue;
            const span = tile.box[axis];
            if (span.start == line.position) {
                result.high = @min(result.high, span.end - distance);
            } else {
                result.low = @max(result.low, span.start + distance);
            }
            result.neighbors += 1;
        }
        return result;
    }

    fn place(self: *Layout, line: Separator, target: u16, removed: ?usize) void {
        for (self.tiles.items, 0..) |*tile, i| {
            if (removed == i or !line.touches(tile.box)) continue;
            const span = &tile.box[line.axis];
            if (span.start == line.position) span.start = target else span.end = target;
        }
    }

    fn move(self: *Layout, line: Separator, delta: i32) bool {
        const range = self.limits(line, null);
        const target = std.math.clamp(@as(i32, line.position) + delta, range.low, range.high);
        if (target == line.position) return false;
        self.place(line, @intCast(target), null);
        return true;
    }

    // 在同一行或同一列中，紧邻的窗格缩到最小尺寸后可以继续推动下一条边。
    // 反向拉开紧靠在一起的最小窗格时，让它们均分释放出来的空间。
    fn slide(self: *Layout, line: Separator, delta: i32) void {
        if (delta == 0) return;
        const axis = line.axis;
        const distance = minimum[axis] + self.gap[axis];
        const forward = delta > 0;
        const desired = @as(i32, line.position) + delta;
        for ([_]bool{ forward, !forward }) |after| {
            const shrinking = after == forward;
            var group: [max_in_line]usize = undefined;
            var count: u16 = 0;
            var edge = line.position;
            collect: while (true) {
                for (self.tiles.items, 0..) |tile, i| {
                    const span = tile.box[axis];
                    if ((if (after) span.start else span.end) != edge or !std.meta.eql(tile.box[1 - axis], line.span)) continue;
                    if (!shrinking and span.length() != distance) break :collect;
                    group[count] = i;
                    count += 1;
                    edge = if (after) span.end else span.start;
                    break;
                } else break;
                if (edge == if (after) self.extent[axis] else 0) break;
                if (shrinking and (if (after) desired + count * distance <= edge else desired >= edge + count * distance)) break;
            }
            if (count < 2) continue;
            if (shrinking) {
                const target: u16 = @intCast(if (after) @min(desired, edge - count * distance) else @max(desired, edge + count * distance));
                for (group[0..count], 0..) |i, n| {
                    const span = &self.tiles.items[i].box[axis];
                    const offset = @as(u16, @intCast(n)) * distance;
                    if (n != 0) {
                        if (after) span.start = target + offset else span.end = target - offset;
                    }
                    if (n + 1 < count) {
                        if (after) span.end = target + offset + distance else span.start = target - offset - distance;
                    }
                }
            } else {
                _ = self.move(line, delta);
                const nearest = self.tiles.items[group[0]].box[axis];
                const whole: Span = if (after) .{ .start = nearest.start, .end = edge } else .{ .start = edge, .end = nearest.end };
                for (group[0..count], 0..) |i, n| self.tiles.items[i].box[axis] = portion(whole, @intCast(if (after) n else count - 1 - n), count);
                return;
            }
        }
        _ = self.move(line, delta);
    }

    pub fn resize(self: *Layout, index: usize, direction: Axis, start: bool, step: i32) bool {
        const axis: usize = @backingInt(direction);
        const box = self.tiles.items[index].box;
        const position = if (start) box[axis].start else box[axis].end;
        if (position == 0 or position == self.extent[axis]) return false;
        const line = self.connected(axis, position, box[1 - axis]);
        if (!self.move(line, step)) return false;
        self.remember(axis);
        return true;
    }

    // 优先让完整覆盖空白区域的邻居接收空间，其次收拢影响窗格最少的接缝。
    fn vacate(self: *Layout, index: usize) void {
        const hole = self.tiles.items[index].box;
        var best: ?Separator = null;
        var best_score: [2]usize = @splat(std.math.maxInt(usize));
        for (axes) |axis| {
            for ([_]u16{ hole[axis].start, hole[axis].end }) |position| {
                if (position == 0 or position == self.extent[axis]) continue;
                const line = self.connected(axis, position, hole[1 - axis]);
                const range = self.limits(line, index);
                const target = if (position == hole[axis].start) hole[axis].end else hole[axis].start;
                if (target < range.low or target > range.high) continue;
                const score = [2]usize{ @intFromBool(!std.meta.eql(line.span, hole[1 - axis])), range.neighbors };
                if (std.mem.order(usize, &score, &best_score) == .lt) {
                    best = line;
                    best_score = score;
                }
            }
        }
        const line = best orelse return self.repack(index);
        const side = hole[line.axis];
        self.place(line, if (line.position == side.start) side.end else side.start, index);
    }

    // 在最小尺寸下无法收拢接缝时，仅重新排列围住空白区域的矩形内的窗格。
    // 同一组窗格的上边界相差不足一个最小高度，水平方向必定容得下它们。
    fn repack(self: *Layout, index: usize) void {
        const hole = self.tiles.items[index].box;
        var region = hole;
        while (true) {
            const previous = region;
            for (self.tiles.items) |tile| {
                const box = tile.box;
                const adjacent = (region[0].overlaps(box[0]) and (box[1].end == hole[1].start or box[1].start == hole[1].end)) or
                    (region[1].overlaps(box[1]) and (box[0].end == hole[0].start or box[0].start == hole[0].end));
                if (!adjacent and !(region[0].overlaps(box[0]) and region[1].overlaps(box[1]))) continue;
                for (axes) |axis| region[axis].include(box[axis]);
            }
            if (std.meta.eql(previous, region)) break;
        }
        const height = minimum[1] + self.gap[1];
        var counts: [max_in_line]u16 = @splat(0);
        var rows: u16 = 0;
        for (self.tiles.items, 0..) |*tile, i| {
            tile.before_drag = tile.box;
            if (i == index or !region[0].overlaps(tile.box[0]) or !region[1].overlaps(tile.box[1])) continue;
            const row = (tile.box[1].start - region[1].start) / height;
            if (counts[row] == 0) rows += 1;
            counts[row] += 1;
        }
        for (self.tiles.items, 0..) |*tile, i| {
            const box = tile.before_drag;
            if (i == index or !region[0].overlaps(box[0]) or !region[1].overlaps(box[1])) continue;
            const row = (box[1].start - region[1].start) / height;
            var y: u16 = 0;
            for (counts[0..row]) |count| y += @intFromBool(count > 0);
            var x: u16 = 0;
            for (self.tiles.items, 0..) |other, j| {
                if (j == index) continue;
                const peer = other.before_drag;
                if (region[0].contains(peer[0].start) and region[1].contains(peer[1].start) and
                    (peer[1].start - region[1].start) / height == row and peer[0].start < box[0].start) x += 1;
            }
            tile.box = .{ portion(region[0], x, counts[row]), portion(region[1], y, rows) };
        }
    }

    fn portion(span: Span, index: u16, count: u16) Span {
        return .{
            .start = span.start + @as(u16, @intCast(@as(u32, span.length()) * index / count)),
            .end = span.start + @as(u16, @intCast(@as(u32, span.length()) * (index + 1) / count)),
        };
    }

    pub fn remove(self: *Layout, index: usize) void {
        if (self.tiles.items.len > 1) self.vacate(index);
        _ = self.tiles.orderedRemove(index);
        for (axes) |axis| self.saveAxis(axis);
    }

    pub fn beginDrag(self: *Layout, press: Point) ?Drag {
        if (self.tiles.items.len < 2 or !self.canvas().contains(press[0], press[1])) return null;
        var drag: Drag = .{ .press = press };
        var nearest: Point = @splat(std.math.maxInt(i32));
        for (self.tiles.items, 0..) |tile, i| {
            const box = tile.box;
            for (axes) |axis| {
                const cross = 1 - axis;
                const side = box[axis];
                const distance = @max(0, @as(i32, box[cross].start) - press[cross], press[cross] - box[cross].end + self.gap[cross] + 1);
                if (distance > self.gap[cross] + 1) continue;
                const edge = @as(i32, side.end) - self.gap[axis] - 1;
                if ((press[axis] == side.start or press[axis] == edge) and self.rect(i).contains(press[0], press[1])) drag.source = i;
                if (side.end == self.extent[axis] or press[axis] < edge or press[axis] > side.end) continue;
                if (drag.lines[axis]) |*line| {
                    if (line.position == side.end) {
                        line.span.include(box[cross]);
                        nearest[axis] = @min(nearest[axis], distance);
                        continue;
                    }
                    if (distance > nearest[axis] or (distance == nearest[axis] and side.end > line.position)) continue;
                }
                nearest[axis] = distance;
                drag.lines[axis] = .{ .axis = axis, .position = side.end, .span = box[cross] };
            }
        }
        if (drag.outer() and drag.source == null) return null;
        for (axes) |axis| {
            if (drag.lines[axis]) |*line| line.* = self.connected(axis, line.position, line.span);
        }
        for (self.tiles.items) |*tile| tile.before_drag = tile.box;
        return drag;
    }

    fn restoreDrag(self: *Layout) void {
        for (self.tiles.items) |*tile| tile.box = tile.before_drag;
    }

    pub fn finishDrag(self: *Layout) void {
        for (axes) |axis| {
            for (self.tiles.items) |tile| {
                if (!std.meta.eql(tile.before_drag[axis], tile.box[axis])) {
                    self.remember(axis);
                    break;
                }
            }
        }
    }

    pub fn center(self: *Layout, drag: Drag) void {
        if (drag.outer()) return;
        const line = drag.line(drag.press);
        const axis = line.axis;
        const cross = 1 - axis;
        const at = drag.press[cross] + self.gap[cross] / 2;
        var first: i32 = 0;
        var second: i32 = 0;
        for (self.tiles.items) |tile| {
            const span = tile.box[axis];
            if (!line.touches(tile.box) or !tile.box[cross].contains(at)) continue;
            if (span.start == line.position) second = span.length() else first = span.length();
        }
        if (first != 0 and second != 0) _ = self.move(line, @divFloor(second - first, 2));
    }

    // 拉到屏幕边缘时，给角落的窗格留出完整的一行或一列。
    fn expandSide(self: *Layout, index: usize, axis: usize) bool {
        const cross = 1 - axis;
        const box = self.tiles.items[index].box;
        const span = box[cross];
        const full = self.extent[cross];
        if (span.length() == full or (span.start != 0 and span.end != full)) return false;
        self.vacate(index);
        var scale: Scale = .{ .extent = full };
        for (self.tiles.items, 0..) |tile, i| {
            if (i != index) scale.add(tile.box[cross]);
        }
        const gap = self.gap[cross];
        const distance = minimum[cross] + gap;
        const need = scale.required(distance);
        if (need + distance > full) {
            self.restoreDrag();
            return false;
        }
        const remaining = @max(need, full - span.length());
        scale.project(remaining, distance, gap, gap);
        const offset = if (span.start == 0) full - remaining else 0;
        for (self.tiles.items, 0..) |*tile, i| {
            if (i == index) {
                tile.box[axis] = .{ .start = 0, .end = self.extent[axis] };
                tile.box[cross] = if (offset == 0) .{ .start = remaining, .end = full } else .{ .start = 0, .end = offset };
            } else {
                tile.box[cross] = scale.map(tile.box[cross], offset);
            }
        }
        return true;
    }

    fn relocate(self: *Layout, index: usize, target: usize, point: Point) void {
        const box = self.tiles.items[target].box;
        for (axes) |axis| {
            const start = point[axis] == box[axis].start;
            if (!start and point[axis] != box[axis].end - self.gap[axis] - 1) continue;
            self.vacate(index);
            if (self.tiles.items[target].box[axis].length() < 2 * (minimum[axis] + self.gap[axis])) {
                self.restoreDrag();
                return;
            }
            self.divide(target, if (start) index else target, if (start) target else index, axis);
            return;
        }
        std.mem.swap(Box, &self.tiles.items[index].box, &self.tiles.items[target].box);
    }

    pub fn dragTo(self: *Layout, drag: Drag, point: Point) void {
        // 每次都以按下时的布局计算，快速拖动、反向拖动和合并鼠标事件的结果一致。
        self.restoreDrag();
        if (std.meta.eql(point, drag.press)) return;
        const junction = drag.lines[0] != null and drag.lines[1] != null;
        if (drag.source) |index| {
            const box = self.tiles.items[index].box;
            const axis: usize = if (drag.lines[0] != null) 0 else 1;
            const cross = 1 - axis;
            if (drag.outer() or (!junction and !box[cross].contains(point[cross]))) {
                for (self.tiles.items, 0..) |_, i| {
                    if (i == index or !self.rect(i).contains(point[0], point[1])) continue;
                    return self.relocate(index, i, point);
                }
            }
            if (!junction and !drag.outer()) {
                const side = box[axis];
                const last = self.extent[axis] - self.gap[axis] - 1;
                if ((point[axis] == 0 and side.end == self.extent[axis]) or (point[axis] == last and side.start == 0)) {
                    if (self.expandSide(index, axis)) return;
                }
            }
        }
        if (drag.outer()) return;
        const line = drag.line(point);
        self.slide(line, point[line.axis] - drag.press[line.axis]);
    }
};

fn expectTiling(layout: *const Layout) !void {
    const expect = std.testing.expect;
    var area: u32 = 0;
    for (layout.tiles.items, 0..) |tile, i| {
        for (axes) |axis| {
            try expect(tile.box[axis].end <= layout.extent[axis]);
            try expect(tile.box[axis].start + minimum[axis] + layout.gap[axis] <= tile.box[axis].end);
        }
        for (layout.tiles.items[0..i]) |other| {
            try expect(!tile.box[0].overlaps(other.box[0]) or !tile.box[1].overlaps(other.box[1]));
        }
        area += @as(u32, tile.box[0].length()) * tile.box[1].length();
    }
    try std.testing.expectEqual(@as(u32, layout.extent[0]) * layout.extent[1], area);
}

test "separating an intersection formed by shrinking the terminal" {
    const allocator = std.testing.allocator;
    var layout = try Layout.init(allocator, .{ .cols = 100, .rows = 30 }, .{ 0, 0 });
    defer layout.deinit(allocator);
    try layout.split(allocator, 0, .right);
    try layout.split(allocator, 0, .down);
    try layout.split(allocator, 1, .down);
    try std.testing.expect(layout.resize(2, .right, false, 10));
    try std.testing.expectEqual(50, layout.rect(1).x);
    try std.testing.expectEqual(60, layout.rect(3).x);
    layout.fit(.{ .cols = 24, .rows = 30 }, .{ 0, 0 });
    try std.testing.expectEqual(12, layout.rect(1).x);
    try std.testing.expectEqual(12, layout.rect(3).x);
    try std.testing.expect(layout.resize(2, .down, true, -2));
    layout.fit(.{ .cols = 200, .rows = 60 }, .{ 0, 0 });
    try expectTiling(&layout);
    try std.testing.expectEqual(26, layout.rect(2).y);
    try std.testing.expectEqual(30, layout.rect(3).y);
    try std.testing.expectEqual(layout.rect(1).x, layout.rect(3).x);
}

test "editing a tiling preserves coverage and minimum sizes" {
    const allocator = std.testing.allocator;
    var generator = std.Random.DefaultPrng.init(1729);
    const random = generator.random();
    var layout = try Layout.init(allocator, .{ .cols = 160, .rows = 60 }, .{ 0, 0 });
    defer layout.deinit(allocator);
    for (0..20000) |_| {
        const len = layout.tiles.items.len;
        const index = random.uintLessThan(usize, len);
        const axis: usize = random.uintLessThan(usize, 2);
        const direction: Axis = if (axis == 0) .right else .down;
        switch (random.uintLessThan(u8, 10)) {
            0, 1, 2 => if (layout.canSplit(index, direction)) {
                try layout.split(allocator, index, direction);
            },
            3 => if (len > 1) {
                layout.remove(index);
            },
            4 => {
                const gaps = Extent{ random.uintLessThan(u16, 6), random.uintLessThan(u16, 4) };
                try layout.checkGaps(gaps);
                layout.fit(.{ .cols = random.intRangeAtMost(u16, 10, 210), .rows = random.intRangeAtMost(u16, 5, 80) }, gaps);
            },
            5 => _ = layout.resize(index, direction, random.boolean(), if (random.boolean()) 1 else -1),
            else => {
                const box = layout.tiles.items[index].box;
                var press: Point = undefined;
                var point: Point = undefined;
                for (axes) |a| {
                    press[a] = random.intRangeLessThan(u16, box[a].start, box[a].end - layout.gap[a]);
                    const limit = layout.extent[a] - layout.gap[a];
                    point[a] = if (random.uintLessThan(u8, 4) == 0) (if (random.boolean()) 0 else limit - 1) else random.uintLessThan(u16, limit);
                }
                press[axis] = if (random.boolean()) box[axis].start else box[axis].end - layout.gap[axis] - 1;
                const drag = layout.beginDrag(press) orelse continue;
                if (random.uintLessThan(u8, 5) == 0) layout.center(drag) else layout.dragTo(drag, point);
                layout.finishDrag();
            },
        }
        try expectTiling(&layout);
    }
}
