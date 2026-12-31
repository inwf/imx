const std = @import("std");
const Rect = @import("pane_render.zig").Rect;
const Size = @import("sys.zig").Size;

pub const Axis = enum(u1) { right, down };
pub const Point = [2]i32;
pub const minimum = [2]u16{ 12, 5 };
const max_in_line = @max(Size.max_cols / minimum[0], Size.max_rows / minimum[1]);
const axes = [2]usize{ 0, 1 };
const Extent = [2]u16;
const maximum = Extent{ Size.max_cols, Size.max_rows };
pub const max_panes = @as(usize, Size.max_cols) * Size.max_rows / (minimum[0] * minimum[1]);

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
    previous: Box = undefined,
    projected: Box = undefined,
    start_cut: usize = undefined,
    end_cut: usize = undefined,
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
    kind: enum { separator, corner, outer } = .separator,

    fn line(self: Drag, point: Point) Separator {
        const horizontal = @abs(point[0] - self.press[0]) >= @abs(point[1] - self.press[1]);
        return if (horizontal) self.lines[0] orelse self.lines[1].? else self.lines[1] orelse self.lines[0].?;
    }
};

pub const Drop = struct {
    target: usize,
    action: enum { swap, left, right, above, below, blocked },

    pub fn previewArea(self: Drop, rect: Rect) ?Rect {
        var area: Rect = .{ .x = rect.x + 1, .y = rect.y + 1, .width = rect.width - 2, .height = rect.height - 2 };
        switch (self.action) {
            .blocked => return null,
            .swap => {},
            .left => area.width /= 2,
            .right => {
                area.x += area.width / 2;
                area.width -= area.width / 2;
            },
            .above => area.height /= 2,
            .below => {
                area.y += area.height / 2;
                area.height -= area.height / 2;
            },
        }
        return area;
    }
};

// 窗格内的点到最近的竖边和横边的距离，边框本身的距离为零。
fn edgeDistances(rect: Rect, point: Point) Extent {
    const x: u16 = @intCast(point[0] - rect.x);
    const y: u16 = @intCast(point[1] - rect.y);
    return .{ @min(x, rect.width - 1 - x), @min(y, rect.height - 1 - y) };
}

fn dropAxis(rect: Rect, point: Point) ?usize {
    const distance = edgeDistances(rect, point);
    if (distance[0] == 0 and distance[1] == 0) return null;

    // 每侧取对应尺寸的 10%，四舍五入后限制范围，中央至少保留一半用于交换。
    const cols = @min(rect.width / 4, std.math.clamp((rect.width + 5) / 10, 3, 8));
    const rows = @min(rect.height / 4, std.math.clamp((rect.height + 5) / 10, 2, 4));
    if (distance[0] >= cols and distance[1] >= rows) return null;

    // 比较距离占各自范围的比例，重叠处选择相对更近的边。
    return if (distance[0] * rows <= distance[1] * cols) 0 else 1;
}

// 每条连续分隔线是一个顶点，每个窗格连接它两侧的顶点。
// 按坐标排序后可以沿两个方向遍历，分别计算最小尺寸和实际位置。
const Scale = struct {
    const Edge = struct {
        tile: *Tile,
        position: u16,
        span: Span,
        start: bool,

        fn lessThan(_: void, a: Edge, b: Edge) bool {
            if (a.position != b.position) return a.position < b.position;
            return a.span.start < b.span.start;
        }
    };

    const Cut = struct {
        position: u16,
        span: Span,
        required: u16 = 0,
        mapped: u16 = 0,
        limit: u16 = undefined,
        fixed: bool = false,
        saved: ?u16 = null,
        changed: bool = false,
    };

    edges: std.ArrayList(Edge) = .empty,
    cuts: std.ArrayList(Cut) = .empty,

    fn reserve(self: *Scale, allocator: std.mem.Allocator, count: usize) !void {
        try self.edges.ensureTotalCapacity(allocator, 2 * count);
        try self.cuts.ensureTotalCapacity(allocator, 2 * count);
    }

    fn build(self: *Scale, tiles: []Tile, axis: usize, skip: ?usize, distance: u16) u16 {
        self.edges.clearRetainingCapacity();
        self.cuts.clearRetainingCapacity();
        for (tiles, 0..) |*tile, i| {
            if (skip == i) continue;
            const span = tile.projected[1 - axis];
            const side = tile.projected[axis];
            self.edges.appendAssumeCapacity(.{ .tile = tile, .position = side.start, .span = span, .start = true });
            self.edges.appendAssumeCapacity(.{ .tile = tile, .position = side.end, .span = span, .start = false });
        }
        std.mem.sortUnstable(Edge, self.edges.items, {}, Edge.lessThan);
        for (self.edges.items) |edge| {
            const previous = self.cuts.getLastOrNull();
            if (previous == null or previous.?.position != edge.position or !previous.?.span.overlaps(edge.span)) {
                self.cuts.appendAssumeCapacity(.{ .position = edge.position, .span = edge.span });
            }
            const index = self.cuts.items.len - 1;
            self.cuts.items[index].span.include(edge.span);
            if (edge.start) edge.tile.start_cut = index else edge.tile.end_cut = index;
        }
        var need: u16 = 0;
        var i = self.edges.items.len;
        while (i != 0) {
            i -= 1;
            const edge = self.edges.items[i];
            if (!edge.start) continue;
            const start = &self.cuts.items[edge.tile.start_cut];
            const end = self.cuts.items[edge.tile.end_cut];
            start.required = @max(start.required, end.required + distance);
            need = @max(need, start.required);
        }
        return need;
    }

    // 已经确定位置的外层分隔线给出局部区域的起点和终点。
    fn target(self: *const Scale, cut: Cut, extent: u16, total: u16, old_gap: u16, gap: u16) u16 {
        var points: [max_in_line + 1]u16 = undefined;
        points[0] = 0;
        var last: usize = 1;
        var index: usize = 0;
        var dest: Span = .{ .start = 0, .end = total };
        var right_edge = extent;
        for (self.cuts.items) |other| {
            if (other.position == 0 or other.position == extent) continue;
            if (other.span.start > cut.span.start or other.span.end < cut.span.end) continue;
            if (other.fixed) {
                if (other.position < cut.position) {
                    points[0] = other.position;
                    dest.start = other.mapped;
                    last = 1;
                    continue;
                }
                right_edge = other.position;
                dest.end = other.mapped;
                break;
            }
            if (other.position == cut.position) index = last;
            points[last] = other.position;
            last += 1;
        }
        points[last] = right_edge;
        var first: usize = 0;
        while (true) {
            const source = Span{ .start = points[first], .end = points[last] };
            const center = source.start + source.length() / 2;
            const count = last - first;
            var equal = true;
            var best: [2]u32 = @splat(std.math.maxInt(u32));
            var pivot = index;
            for (first + 1..last) |i| {
                const left = points[i] - points[i - 1];
                const right = points[i + 1] - points[i];
                if (points[i] - source.start != source.length() * (i - first) / count) equal = false;
                // 优先保留连续均分的区域，其余分隔线按距区域中点的距离选择。
                const score = [2]u32{ @intFromBool(left == right or left + 1 == right), @abs(@as(i32, points[i]) - center) };
                if (std.mem.order(u32, &score, &best) == .lt) {
                    best = score;
                    pivot = i;
                }
            }
            if (equal) return dest.start + @as(u16, @intCast(dest.length() * (index - first) / count));
            const before = points[pivot] - source.start - old_gap;
            const mapped = if (points[pivot] == center or dest.length() <= 2 * gap)
                dest.start + dest.length() / 2
            else
                dest.start + gap + @as(u16, @intCast(@as(u32, before) * (dest.length() - 2 * gap) / (source.length() - 2 * old_gap)));
            if (pivot == index) return mapped;
            if (pivot < index) {
                first = pivot;
                dest.start = mapped;
            } else {
                last = pivot;
                dest.end = mapped;
            }
        }
    }

    // 同一批分隔线确定位置后，沿窗格两端传播上下限，后续调整仅使用剩余空间。
    fn constrain(self: *Scale, distance: u16) void {
        for (self.edges.items) |edge| {
            if (!edge.start) continue;
            const start = self.cuts.items[edge.tile.start_cut].mapped;
            const end = &self.cuts.items[edge.tile.end_cut];
            end.mapped = @max(end.mapped, start + distance);
        }
        for (self.cuts.items) |*cut| {
            if (cut.fixed) cut.limit = cut.mapped;
        }
        var i = self.edges.items.len;
        while (i != 0) {
            i -= 1;
            const edge = self.edges.items[i];
            if (!edge.start) continue;
            const start = &self.cuts.items[edge.tile.start_cut];
            const end = self.cuts.items[edge.tile.end_cut];
            start.limit = @min(start.limit, end.limit - distance);
        }
    }

    fn preserve(self: *Scale, axis: usize) void {
        for (self.edges.items) |edge| {
            const tile = edge.tile;
            const cut = &self.cuts.items[if (edge.start) tile.start_cut else tile.end_cut];
            const previous = if (edge.start) tile.previous[axis].start else tile.previous[axis].end;
            const saved = if (edge.start) tile.reference[axis].start else tile.reference[axis].end;
            if (previous != edge.position or (cut.saved != null and cut.saved.? != saved)) cut.changed = true;
            cut.saved = saved;
        }
    }

    fn project(self: *Scale, axis: usize, extent: u16, total: u16, old_gap: u16, gap: u16, offset: u16) void {
        const distance = minimum[axis] + gap;
        for (self.cuts.items) |*cut| {
            cut.limit = total - cut.required;
            if (cut.position == 0 or cut.position == extent) {
                cut.mapped = if (cut.position == 0) 0 else total;
                cut.fixed = true;
            } else if (!cut.changed and cut.saved != null) {
                cut.mapped = @min(cut.limit, cut.saved.?);
                cut.fixed = true;
            }
        }
        self.constrain(distance);
        while (true) {
            var longest: u16 = 0;
            for (self.cuts.items) |cut| {
                if (!cut.fixed) longest = @max(longest, cut.span.length());
            }
            if (longest == 0) break;
            for (self.cuts.items) |*cut| {
                if (cut.fixed or cut.span.length() != longest) continue;
                const desired = self.target(cut.*, extent, total, old_gap, gap);
                cut.mapped = std.math.clamp(desired, cut.mapped, cut.limit);
            }
            for (self.cuts.items) |*cut| {
                if (cut.span.length() == longest) cut.fixed = true;
            }
            self.constrain(distance);
        }
        for (self.edges.items) |edge| {
            if (!edge.start) continue;
            edge.tile.projected[axis] = .{
                .start = offset + self.cuts.items[edge.tile.start_cut].mapped,
                .end = offset + self.cuts.items[edge.tile.end_cut].mapped,
            };
        }
    }
};

// 工作区只保存用户调整过的参考矩形。当前窗口投影可能经过裁切或取整，不能用作下次缩放的基准。
pub const Reference = struct {
    extent: Extent,
    gap: Extent,
    boxes: []const [4]u16, // left, top, right, bottom（右下边均不包含）

    pub fn capture(allocator: std.mem.Allocator, layout: *const Layout) !Reference {
        const boxes = try allocator.alloc([4]u16, layout.tiles.items.len);
        for (layout.tiles.items, boxes) |tile, *dest| {
            const b = tile.reference;
            dest.* = .{ b[0].start, b[1].start, b[0].end, b[1].end };
        }
        return .{ .extent = layout.reference_extent, .gap = layout.reference_gap, .boxes = boxes };
    }

    pub fn validate(self: Reference) !void {
        for (axes) |axis| {
            const gap = self.gap[axis];
            if (gap > 255 or self.extent[axis] < minimum[axis] + gap or self.extent[axis] > maximum[axis] + gap) return error.InvalidWorkspaceGeometry;
        }
        if (self.boxes.len == 0 or self.boxes.len > max_panes) return error.InvalidWorkspaceGeometry;
        var area: u32 = 0;
        for (self.boxes, 0..) |box, index| {
            for (axes) |axis| {
                const end = box[axis + 2];
                if (end > self.extent[axis] or end -| box[axis] < minimum[axis] + self.gap[axis]) return error.InvalidWorkspaceGeometry;
            }
            for (self.boxes[0..index]) |other| {
                if (box[0] < other[2] and box[2] > other[0] and box[1] < other[3] and box[3] > other[1]) return error.InvalidWorkspaceGeometry;
            }
            area += @as(u32, box[2] - box[0]) * (box[3] - box[1]);
        }
        if (area != @as(u32, self.extent[0]) * self.extent[1]) return error.InvalidWorkspaceGeometry;
    }

    pub fn restore(self: Reference, allocator: std.mem.Allocator, size: Size, gap: Extent) !Layout {
        try self.validate();
        var layout: Layout = .{ .extent = self.extent, .gap = self.gap, .reference_extent = self.extent, .reference_gap = self.gap };
        errdefer layout.deinit(allocator);
        try layout.scale.reserve(allocator, self.boxes.len);
        try layout.tiles.ensureTotalCapacity(allocator, self.boxes.len);
        for (self.boxes) |box| {
            const reference: Box = .{ .{ .start = box[0], .end = box[2] }, .{ .start = box[1], .end = box[3] } };
            layout.tiles.appendAssumeCapacity(.{ .box = reference, .reference = reference });
        }
        try layout.fit(size, gap);
        return layout;
    }
};

pub const Layout = struct {
    // 与工作区的窗格列表保持相同的顺序，移动窗格只改变矩形。
    tiles: std.ArrayList(Tile) = .empty,
    scale: Scale = .{},
    extent: Extent,
    gap: Extent,
    reference_extent: Extent,
    reference_gap: Extent,

    pub fn init(allocator: std.mem.Allocator, size: Size, gap: Extent) !Layout {
        const extent = Extent{ @max(size.cols, minimum[0]) + gap[0], @max(size.rows, minimum[1]) + gap[1] };
        const box = Box{ .{ .start = 0, .end = extent[0] }, .{ .start = 0, .end = extent[1] } };
        var self: Layout = .{ .extent = extent, .gap = gap, .reference_extent = extent, .reference_gap = gap };
        errdefer self.deinit(allocator);
        try self.scale.reserve(allocator, 1);
        try self.tiles.append(allocator, .{ .box = box, .reference = box });
        return self;
    }

    pub fn deinit(self: *Layout, allocator: std.mem.Allocator) void {
        self.scale.cuts.deinit(allocator);
        self.scale.edges.deinit(allocator);
        self.tiles.deinit(allocator);
    }

    pub fn canvas(self: *const Layout) Rect {
        return .{ .width = self.extent[0] - self.gap[0], .height = self.extent[1] - self.gap[1] };
    }

    pub fn rect(self: *const Layout, index: usize) Rect {
        const box = self.tiles.items[index].box;
        return .{ .x = box[0].start, .y = box[1].start, .width = box[0].length() - self.gap[0], .height = box[1].length() - self.gap[1] };
    }

    fn snapshot(self: *Layout) void {
        for (self.tiles.items) |*tile| tile.previous = tile.box;
    }

    fn minimumExtent(self: *Layout, axis: usize, gap: u16) u16 {
        return self.scale.build(self.tiles.items, axis, null, minimum[axis] + gap);
    }

    fn validateReference(self: *Layout, gap: Extent) !void {
        for (self.tiles.items) |*tile| tile.projected = tile.reference;
        for (axes) |axis| {
            if (self.minimumExtent(axis, gap[axis]) > maximum[axis] + gap[axis]) return error.InvalidTerminalSize;
        }
    }

    fn project(self: *Layout, available: Extent, gap: Extent, first: usize) Extent {
        for (self.tiles.items) |*tile| tile.projected = tile.reference;
        var extent = available;
        // 一个方向的移动可以把十字交点变成 T 形交点，另一个方向要按更新后的邻接关系计算。
        for ([_]usize{ first, 1 - first }) |axis| {
            if (available[axis] == self.reference_extent[axis] and gap[axis] == self.reference_gap[axis]) continue;
            const need = self.minimumExtent(axis, gap[axis]);
            extent[axis] = @max(available[axis], need);
            self.scale.project(axis, self.reference_extent[axis], extent[axis], self.reference_gap[axis], gap[axis], 0);
        }
        return extent;
    }

    pub fn fit(self: *Layout, size: Size, gap: Extent) !void {
        // 缩小时临时重合的分隔线在恢复窗口后会再次分离。
        if (!std.meta.eql(gap, self.gap)) try self.validateReference(gap);
        const available = Extent{ size.cols + gap[0], size.rows + gap[1] };
        var extent = self.project(available, gap, 0);
        // 两个方向同时缩放时，错开的边可能重新相交。选择能让更多窗格留在视口内的布局。
        const resize_x = available[0] != self.reference_extent[0] or gap[0] != self.reference_gap[0];
        const resize_y = available[1] != self.reference_extent[1] or gap[1] != self.reference_gap[1];
        if (resize_x and resize_y and !std.meta.eql(extent, available)) {
            const other = self.project(available, gap, 1);
            const limit = Extent{ Size.max_cols + gap[0], Size.max_rows + gap[1] };
            const fits = other[0] <= limit[0] and other[1] <= limit[1];
            const smaller = @as(u32, other[0]) * other[1] <= @as(u32, extent[0]) * extent[1];
            if (fits and (extent[0] > limit[0] or extent[1] > limit[1] or smaller)) {
                extent = other;
            } else {
                extent = self.project(available, gap, 0);
            }
        }
        const canvas_size: Size = .{ .cols = extent[0] - gap[0], .rows = extent[1] - gap[1] };
        try canvas_size.validate();
        for (self.tiles.items) |*tile| tile.box = tile.projected;
        self.extent = extent;
        self.gap = gap;
    }

    pub fn canSplit(self: *const Layout, index: usize, direction: Axis) bool {
        const axis = @backingInt(direction);
        return self.tiles.items[index].box[axis].length() >= 2 * (minimum[axis] + self.gap[axis]);
    }

    pub fn split(self: *Layout, allocator: std.mem.Allocator, index: usize, direction: Axis) !void {
        const axis = @backingInt(direction);
        try self.scale.reserve(allocator, self.tiles.items.len + 1);
        self.snapshot();
        try self.tiles.append(allocator, self.tiles.items[index]);
        self.divide(index, index, self.tiles.items.len - 1, axis);
        self.rememberChanges();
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
        self.snapshot();
        if (!self.move(line, step)) return false;
        self.rememberChanges();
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
        for (self.tiles.items, 0..) |tile, i| {
            if (i == index or !region[0].overlaps(tile.box[0]) or !region[1].overlaps(tile.box[1])) continue;
            const row = (tile.box[1].start - region[1].start) / height;
            if (counts[row] == 0) rows += 1;
            counts[row] += 1;
        }
        for (self.tiles.items, 0..) |*tile, i| {
            const box = tile.previous;
            if (i == index or !region[0].overlaps(box[0]) or !region[1].overlaps(box[1])) continue;
            const row = (box[1].start - region[1].start) / height;
            var y: u16 = 0;
            for (counts[0..row]) |count| y += @intFromBool(count > 0);
            var x: u16 = 0;
            for (self.tiles.items, 0..) |other, j| {
                if (j == index) continue;
                const peer = other.previous;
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
        self.snapshot();
        if (self.tiles.items.len > 1) self.vacate(index);
        _ = self.tiles.orderedRemove(index);
        self.rememberChanges();
    }

    pub fn beginDrag(self: *Layout, press: Point, alt: bool) ?Drag {
        if (self.tiles.items.len < 2 or !self.canvas().contains(press[0], press[1])) return null;
        var drag: Drag = .{ .press = press };
        var nearest: Point = @splat(std.math.maxInt(i32));
        for (self.tiles.items, 0..) |tile, i| {
            const box = tile.box;
            const bounds = self.rect(i);
            if (bounds.contains(press[0], press[1])) {
                const distance = edgeDistances(bounds, press);
                const vertical = distance[0] == 0;
                const horizontal = distance[1] == 0;
                // 角点只沿边框延伸。按住 Alt 时仍可拖动整个交点。
                if (!alt and ((horizontal and distance[0] <= 2) or (vertical and distance[1] <= 1))) {
                    self.snapshot();
                    return .{ .press = press, .source = i, .kind = .corner };
                }
                if (vertical or horizontal) drag.source = i;
            }
            for (axes) |axis| {
                const cross = 1 - axis;
                const side = box[axis];
                const distance = @max(0, @as(i32, box[cross].start) - press[cross], press[cross] - box[cross].end + self.gap[cross] + 1);
                if (distance > self.gap[cross] + 1) continue;
                const edge = @as(i32, side.end) - self.gap[axis] - 1;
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
        // T 形交点的一侧可能是完整直边。按下直边只调整这条边所在的方向。
        if (drag.source) |index| {
            const distance = edgeDistances(self.rect(index), press);
            for (axes) |axis| {
                if (distance[axis] != 0) drag.lines[axis] = null;
            }
        }
        if (drag.lines[0] == null and drag.lines[1] == null) {
            if (drag.source == null) return null;
            drag.kind = .outer;
        }
        for (axes) |axis| {
            if (drag.lines[axis]) |*line| line.* = self.connected(axis, line.position, line.span);
        }
        self.snapshot();
        return drag;
    }

    fn restoreDrag(self: *Layout) void {
        for (self.tiles.items) |*tile| tile.box = tile.previous;
    }

    // 窗口缩小时，将改动映射回参考尺寸，独立且未移动的分隔线保留各自的参考位置。
    fn rememberAxis(self: *Layout, axis: usize, changed: bool) void {
        const old = self.reference_extent[axis];
        const current = self.extent[axis];
        const gap = self.reference_gap[axis];
        if (current == old and self.gap[axis] == gap) return;
        if ((!changed or current < old or self.gap[axis] > gap) and self.minimumExtent(axis, gap) <= old) {
            self.scale.preserve(axis);
            self.scale.project(axis, current, old, self.gap[axis], gap, 0);
            // 恢复分隔线可能使另一方向的两段边界相连，必须容得下当前间距。
            const cross = 1 - axis;
            if (self.gap[cross] <= self.reference_gap[cross] or
                self.minimumExtent(cross, self.gap[cross]) <= maximum[cross] + self.gap[cross]) return;
            for (self.tiles.items) |*tile| tile.projected[axis] = tile.box[axis];
        }
        self.reference_extent[axis] = current;
        self.reference_gap[axis] = self.gap[axis];
    }

    pub fn rememberChanges(self: *Layout) void {
        var changed = [2]bool{ false, false };
        for (self.tiles.items) |*tile| {
            tile.projected = tile.box;
            for (axes) |axis| {
                if (!std.meta.eql(tile.previous[axis], tile.box[axis])) changed[axis] = true;
            }
        }
        if (!changed[0] and !changed[1]) return;
        const first: usize = if (changed[0]) 0 else 1;
        self.rememberAxis(first, true);
        self.rememberAxis(1 - first, changed[1 - first]);
        for (self.tiles.items) |*tile| tile.reference = tile.projected;
    }

    pub fn center(self: *Layout, drag: Drag) void {
        if (drag.kind != .separator) return;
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
        for (self.tiles.items) |*tile| tile.projected = tile.box;
        const gap = self.gap[cross];
        const distance = minimum[cross] + gap;
        const need = self.scale.build(self.tiles.items, cross, index, distance);
        if (need + distance > full) {
            self.restoreDrag();
            return false;
        }
        const remaining = @max(need, full - span.length());
        const offset = if (span.start == 0) full - remaining else 0;
        self.scale.project(cross, full, remaining, gap, gap, offset);
        for (self.tiles.items, 0..) |*tile, i| {
            if (i == index) {
                tile.box[axis] = .{ .start = 0, .end = self.extent[axis] };
                tile.box[cross] = if (offset == 0) .{ .start = remaining, .end = full } else .{ .start = 0, .end = offset };
            } else {
                tile.box[cross] = tile.projected[cross];
            }
        }
        return true;
    }

    // 预览和松开时使用相同的目标判定。停留在原窗格或间距内时不移动。
    pub fn dropAt(self: *Layout, source: usize, point: Point) ?Drop {
        for (0..self.tiles.items.len) |target| {
            const bounds = self.rect(target);
            if (source == target or !bounds.contains(point[0], point[1])) continue;
            const axis = dropAxis(bounds, point) orelse return .{ .target = target, .action = .swap };
            const start = if (axis == 0) point[0] < bounds.x + bounds.width / 2 else point[1] < bounds.y + bounds.height / 2;
            // 腾出原位置后，目标窗格可能变宽或变高。
            self.vacate(source);
            defer self.restoreDrag();
            if (self.tiles.items[target].box[axis].length() < 2 * (minimum[axis] + self.gap[axis]))
                return .{ .target = target, .action = .blocked };
            return .{ .target = target, .action = if (axis == 0)
                (if (start) .left else .right)
            else
                (if (start) .above else .below) };
        }
        return null;
    }

    fn relocate(self: *Layout, source: usize, drop: Drop) void {
        switch (drop.action) {
            .blocked => return,
            .swap => std.mem.swap(Box, &self.tiles.items[source].box, &self.tiles.items[drop.target].box),
            .left, .right, .above, .below => {
                const start = drop.action == .left or drop.action == .above;
                const axis: usize = if (drop.action == .left or drop.action == .right) 0 else 1;
                self.vacate(source);
                self.divide(drop.target, if (start) source else drop.target, if (start) drop.target else source, axis);
            },
        }
    }

    pub fn dragTo(self: *Layout, drag: Drag, point: Point) void {
        // 每次都以按下时的布局计算，快速拖动、反向拖动和合并鼠标事件的结果一致。
        self.restoreDrag();
        if (std.meta.eql(point, drag.press)) return;
        if (drag.kind == .corner) {
            const source = drag.source.?;
            if (self.dropAt(source, point)) |drop| self.relocate(source, drop);
            return;
        }
        if (drag.kind == .outer) return;
        const junction = drag.lines[0] != null and drag.lines[1] != null;
        if (drag.source) |index| {
            const box = self.tiles.items[index].box;
            const axis: usize = if (drag.lines[0] != null) 0 else 1;
            const cross = 1 - axis;
            if (!junction and box[cross].contains(point[cross])) {
                const side = box[axis];
                const last = self.extent[axis] - self.gap[axis] - 1;
                if ((point[axis] == 0 and side.end == self.extent[axis]) or (point[axis] == last and side.start == 0)) {
                    if (self.expandSide(index, axis)) return;
                }
            }
        }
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

test "restoring a workspace uses reference edges across viewport changes" {
    const allocator = std.testing.allocator;
    const size = Size{ .cols = 167, .rows = 41 };
    const gap = Extent{ 2, 1 };
    var original = try Layout.init(allocator, size, gap);
    defer original.deinit(allocator);
    try original.split(allocator, 0, .down);
    try original.split(allocator, 0, .right);
    try original.split(allocator, 1, .right);
    try std.testing.expect(original.resize(0, .right, false, 7));
    try std.testing.expect(original.resize(1, .right, false, -13));
    const small = Size{ .cols = 23, .rows = 10 };
    try original.fit(small, gap);
    const reference = try Reference.capture(allocator, &original);
    defer allocator.free(reference.boxes);
    var restored = try reference.restore(allocator, .{ .cols = 83, .rows = 22 }, .{ 0, 0 });
    defer restored.deinit(allocator);
    try original.fit(size, gap);
    for (0..1000) |_| {
        try restored.fit(small, .{ 0, 0 });
        try restored.fit(size, gap);
    }
    try expectTiling(&restored);
    for (0..4) |i| try std.testing.expectEqual(original.rect(i), restored.rect(i));
}

test "workspace reference rejects malformed, overlapping and incomplete tilings" {
    var boxes = [_][4]u16{ .{ 0, 0, 20, 10 }, .{ 20, 0, 40, 10 } };
    var ref = Reference{ .boxes = &boxes, .gap = .{ 1, 1 }, .extent = .{ 40, 10 } };
    try ref.validate();
    for ([_]u16{ 0, 18, 21, 40, 65535 }) |left| {
        boxes[1][0] = left;
        try std.testing.expectError(error.InvalidWorkspaceGeometry, ref.validate());
    }
    boxes[1][0] = 20;
    ref.gap[0] = 65535;
    try std.testing.expectError(error.InvalidWorkspaceGeometry, ref.validate());
}

test "move preview partitions odd pane interiors without gaps or borders" {
    const rect: Rect = .{ .x = 7, .y = 3, .width = 15, .height = 7 };
    var drop: Drop = .{ .target = 1, .action = .swap };
    try std.testing.expectEqual(Rect{ .x = 8, .y = 4, .width = 13, .height = 5 }, drop.previewArea(rect).?);
    drop.action = .left;
    try std.testing.expectEqual(Rect{ .x = 8, .y = 4, .width = 6, .height = 5 }, drop.previewArea(rect).?);
    drop.action = .right;
    try std.testing.expectEqual(Rect{ .x = 14, .y = 4, .width = 7, .height = 5 }, drop.previewArea(rect).?);
    drop.action = .above;
    try std.testing.expectEqual(Rect{ .x = 8, .y = 4, .width = 13, .height = 2 }, drop.previewArea(rect).?);
    drop.action = .below;
    try std.testing.expectEqual(Rect{ .x = 8, .y = 6, .width = 13, .height = 3 }, drop.previewArea(rect).?);
    drop.action = .blocked;
    try std.testing.expect(drop.previewArea(rect) == null);
}

test "the four corners of a junction select distinct panes and Alt resizes both rows" {
    const allocator = std.testing.allocator;
    var layout = try Layout.init(allocator, .{ .cols = 100, .rows = 30 }, .{ 0, 0 });
    defer layout.deinit(allocator);
    try layout.split(allocator, 0, .down);
    try layout.split(allocator, 0, .right);
    try layout.split(allocator, 1, .right);
    for ([_]Point{ .{ 49, 14 }, .{ 49, 15 }, .{ 50, 14 }, .{ 50, 15 } }, 0..) |point, index| {
        const dx: i32 = if (point[0] == 49) -1 else 1;
        const dy: i32 = if (point[1] == 14) -1 else 1;
        for ([_]Point{ point, .{ point[0] + dx, point[1] }, .{ point[0] + 2 * dx, point[1] }, .{ point[0], point[1] + dy } }) |press| {
            const corner = layout.beginDrag(press, false).?;
            try std.testing.expectEqual(.corner, corner.kind);
            try std.testing.expectEqual(index, corner.source.?);
            try std.testing.expectEqual(.separator, layout.beginDrag(press, true).?.kind);
        }
        try std.testing.expect(layout.beginDrag(.{ point[0] + dx, point[1] + dy }, false) == null);
        try std.testing.expectEqual(.separator, layout.beginDrag(.{ point[0] + 3 * dx, point[1] }, false).?.kind);
        try std.testing.expectEqual(.separator, layout.beginDrag(.{ point[0], point[1] + 2 * dy }, false).?.kind);
    }
    const separator = layout.beginDrag(.{ 49, 14 }, true).?;
    try std.testing.expectEqual(.separator, separator.kind);
    layout.dragTo(separator, .{ 59, 14 });
    try std.testing.expectEqual(60, layout.rect(0).width);
    try std.testing.expectEqual(60, layout.rect(1).width);
    try expectTiling(&layout);
}

test "drop zones scale with the visible pane and preserve the center at minimum size" {
    const Case = struct { width: u16, height: u16, cols: u16, rows: u16 };
    for ([_]Case{
        .{ .width = 12, .height = 5, .cols = 3, .rows = 1 },
        .{ .width = 30, .height = 10, .cols = 3, .rows = 2 },
        .{ .width = 45, .height = 25, .cols = 5, .rows = 3 },
        .{ .width = 50, .height = 15, .cols = 5, .rows = 2 },
        .{ .width = 80, .height = 24, .cols = 8, .rows = 2 },
        .{ .width = 120, .height = 60, .cols = 8, .rows = 4 },
    }) |case| {
        const rect: Rect = .{ .x = 7, .y = 3, .width = case.width, .height = case.height };
        const mid_x = rect.x + rect.width / 2;
        const mid_y = rect.y + rect.height / 2;
        for (0..rect.width) |x| {
            const axis = dropAxis(rect, .{ rect.x + @as(i32, @intCast(x)), mid_y });
            const expected: ?usize = if (x < case.cols or x >= rect.width - case.cols) 0 else null;
            try std.testing.expectEqual(expected, axis);
        }
        for (0..rect.height) |y| {
            const axis = dropAxis(rect, .{ mid_x, rect.y + @as(i32, @intCast(y)) });
            const expected: ?usize = if (y < case.rows or y >= rect.height - case.rows) 1 else null;
            try std.testing.expectEqual(expected, axis);
        }
    }
}

test "overlapping drop zones use relative distances before vacating the source" {
    const allocator = std.testing.allocator;
    var layout = try Layout.init(allocator, .{ .cols = 124, .rows = 30 }, .{ 4, 0 });
    defer layout.deinit(allocator);
    try layout.split(allocator, 0, .right);
    const drag = layout.beginDrag(.{ 57, 0 }, false).?;
    try std.testing.expectEqual(.corner, drag.kind);
    try std.testing.expect(layout.dropAt(0, .{ 59, 1 }) == null);
    try std.testing.expect(layout.dropAt(0, .{ 63, 0 }) == null);
    // 目标窗格为 60 列、30 行。左右各占 6 列，上下各占 3 行。
    try std.testing.expectEqual(.swap, layout.dropAt(0, .{ 64, 0 }).?.action);
    try std.testing.expectEqual(.left, layout.dropAt(0, .{ 65, 1 }).?.action);
    try std.testing.expectEqual(.above, layout.dropAt(0, .{ 67, 1 }).?.action);
    try std.testing.expectEqual(.right, layout.dropAt(0, .{ 121, 28 }).?.action);
    try std.testing.expectEqual(.below, layout.dropAt(0, .{ 120, 28 }).?.action);
    try std.testing.expectEqual(.swap, layout.dropAt(0, .{ 123, 29 }).?.action);
    try std.testing.expectEqual(.swap, layout.dropAt(0, .{ 70, 3 }).?.action);
    try std.testing.expectEqual(64, layout.rect(1).x);
    try expectTiling(&layout);
}

test "straight edge at a T junction keeps its resize axis past the endpoint" {
    const allocator = std.testing.allocator;
    var layout = try Layout.init(allocator, .{ .cols = 100, .rows = 30 }, .{ 0, 0 });
    defer layout.deinit(allocator);
    try layout.split(allocator, 0, .right);
    try layout.split(allocator, 1, .down);
    const edge = layout.beginDrag(.{ 49, 14 }, false).?;
    layout.dragTo(edge, .{ 53, 26 });
    try std.testing.expectEqual(54, layout.rect(0).width);
    try std.testing.expectEqual(15, layout.rect(1).height);
    try std.testing.expectEqual(15, layout.rect(2).y);
    try expectTiling(&layout);
}

test "equal neighbors retain their shares after resizing an off-center split with gaps" {
    const allocator = std.testing.allocator;
    for ([_]u16{ 100, 132 }, [_]u16{ 188, 222 }, [_]u16{ 24, 36 }, [_]u16{ 48, 66 }) |width, expanded, left, expected| {
        var layout = try Layout.init(allocator, .{ .cols = width, .rows = 30 }, .{ 12, 0 });
        defer layout.deinit(allocator);
        try layout.split(allocator, 0, .right);
        try std.testing.expect(layout.resize(0, .right, false, @as(i32, left) - layout.rect(0).width));
        try layout.split(allocator, 1, .right);
        try layout.fit(.{ .cols = expanded, .rows = 30 }, layout.gap);
        try expectTiling(&layout);
        try std.testing.expectEqual(expected, layout.rect(0).width);
        try std.testing.expectEqual(layout.rect(1).width, layout.rect(2).width);
    }
}

test "local equal split uses the actual position of a minimum width neighbor" {
    const allocator = std.testing.allocator;
    var layout = try Layout.init(allocator, .{ .cols = 100, .rows = 30 }, .{ 0, 0 });
    defer layout.deinit(allocator);
    try layout.split(allocator, 0, .right);
    try std.testing.expect(layout.resize(0, .right, false, -30));
    try layout.split(allocator, 1, .down);
    try layout.split(allocator, 1, .right);
    try layout.fit(.{ .cols = 48, .rows = 30 }, layout.gap);
    try expectTiling(&layout);
    try std.testing.expectEqual(12, layout.rect(0).width);
    try std.testing.expectEqual(18, layout.rect(1).width);
    try std.testing.expectEqual(18, layout.rect(3).width);
}

fn splitRows(allocator: std.mem.Allocator) !Layout {
    var layout = try Layout.init(allocator, .{ .cols = 100, .rows = 30 }, .{ 0, 0 });
    errdefer layout.deinit(allocator);
    try layout.split(allocator, 0, .down);
    try layout.split(allocator, 0, .right);
    try layout.split(allocator, 1, .right);
    try layout.split(allocator, 0, .right);
    try layout.split(allocator, 3, .right);
    return layout;
}

test "gap validation counts independent rows separately and preserves the layout on failure" {
    var layout = try splitRows(std.testing.allocator);
    defer layout.deinit(std.testing.allocator);
    const size = Size{ .cols = 436, .rows = 30 };
    try layout.fit(size, .{ 200, 0 });
    try std.testing.expectError(error.InvalidTerminalSize, layout.fit(size, .{ 255, 0 }));
    try expectTiling(&layout);
    try std.testing.expectEqual(200, layout.gap[0]);
    try std.testing.expectEqual(436, layout.canvas().width);
    try std.testing.expectEqual(424, layout.rect(2).x);
    try std.testing.expectEqual(424, layout.rect(5).x);
}

test "gap changes must allow the saved layout to reopen after shrinking" {
    var layout = try splitRows(std.testing.allocator);
    defer layout.deinit(std.testing.allocator);
    try std.testing.expect(layout.resize(0, .down, false, 3));
    const small = Size{ .cols = 100, .rows = 10 };
    const original = Size{ .cols = 100, .rows = 30 };
    try layout.fit(small, layout.gap);
    try std.testing.expectError(error.InvalidTerminalSize, layout.fit(small, .{ 160, 0 }));
    try std.testing.expectEqual(0, layout.gap[0]);
    try std.testing.expectEqual(5, layout.rect(1).y);
    try layout.fit(original, layout.gap);
    try std.testing.expectEqual(18, layout.rect(1).y);
    try std.testing.expectEqual(15, layout.rect(3).y);
    try layout.fit(small, .{ 154, 0 });
    try layout.fit(original, layout.gap);
    try expectTiling(&layout);
    try std.testing.expectEqual(510, layout.canvas().width);
}

test "editing one compressed row preserves the proportions of the other row" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |mouse| {
        var layout = try Layout.init(allocator, .{ .cols = 100, .rows = 30 }, .{ 0, 0 });
        defer layout.deinit(allocator);
        try layout.split(allocator, 0, .down);
        try layout.split(allocator, 0, .right);
        try layout.split(allocator, 1, .right);
        try std.testing.expect(layout.resize(1, .right, false, 30));
        try layout.fit(.{ .cols = 40, .rows = 30 }, layout.gap);
        try std.testing.expectEqual(28, layout.rect(1).width);
        if (mouse) {
            const drag = layout.beginDrag(.{ 20, 7 }, false).?;
            layout.dragTo(drag, .{ 24, 7 });
            layout.rememberChanges();
        } else {
            try std.testing.expect(layout.resize(0, .right, false, 4));
        }
        try std.testing.expectEqual(24, layout.rect(0).width);
        try layout.fit(.{ .cols = 100, .rows = 30 }, layout.gap);
        try expectTiling(&layout);
        try std.testing.expectEqual(60, layout.rect(0).width);
        try std.testing.expectEqual(80, layout.rect(1).width);
    }
}

test "resizing both axes can open an intersection at the minimum pane height" {
    var layout = try splitRows(std.testing.allocator);
    defer layout.deinit(std.testing.allocator);
    try std.testing.expect(layout.resize(0, .down, false, 3));
    try layout.fit(.{ .cols = 36, .rows = 10 }, .{ 0, 0 });
    try expectTiling(&layout);
    try std.testing.expectEqual(36, layout.canvas().width);
    try std.testing.expectEqual(10, layout.canvas().height);
    try layout.fit(.{ .cols = 100, .rows = 30 }, .{ 0, 0 });
    try std.testing.expectEqual(18, layout.rect(1).y);
    try std.testing.expectEqual(15, layout.rect(3).y);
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
    try layout.fit(.{ .cols = 24, .rows = 30 }, .{ 0, 0 });
    try std.testing.expectEqual(12, layout.rect(1).x);
    try std.testing.expectEqual(12, layout.rect(3).x);
    try std.testing.expect(layout.resize(2, .down, true, -2));
    try layout.fit(.{ .cols = 200, .rows = 60 }, .{ 0, 0 });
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
                try layout.fit(.{ .cols = random.intRangeAtMost(u16, 10, 210), .rows = random.intRangeAtMost(u16, 5, 80) }, gaps);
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
                const drag = layout.beginDrag(press, false) orelse continue;
                if (random.uintLessThan(u8, 5) == 0) layout.center(drag) else layout.dragTo(drag, point);
                layout.rememberChanges();
            },
        }
        try expectTiling(&layout);
    }
}
