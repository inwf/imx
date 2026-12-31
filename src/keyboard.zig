const std = @import("std");
const vaxis = @import("vaxis");
const vt = @import("ghostty-vt");

pub const Action = enum {
    detach,
    split_right,
    split_down,
    close_pane,
    zoom_pane,
    select_all,
    copy_selection,
    focus_left,
    focus_right,
    focus_up,
    focus_down,
    resize_left,
    resize_right,
    resize_up,
    resize_down,
    shrink_left,
    shrink_right,
    shrink_up,
    shrink_down,
    focus_0,
    focus_1,
    focus_2,
    focus_3,
    focus_4,
    focus_5,
    focus_6,
    focus_7,
    focus_8,
    focus_9,
    workspace_select,
    workspace_previous,
    workspace_next,

    pub fn namedOnly(self: Action) bool {
        return switch (self) {
            .workspace_select, .workspace_previous, .workspace_next => true,
            else => false,
        };
    }
};
pub const Modifiers = vaxis.Key.Modifiers;

pub const Binding = struct {
    codepoint: u21,
    mods: Modifiers = .{},

    pub fn keyCodepoint(name: []const u8) !u21 {
        inline for (.{ "enter", "tab", "escape", "space", "backspace", "insert", "delete", "left", "right", "up", "down", "page_up", "page_down", "home", "end", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12" }) |key| {
            if (std.ascii.eqlIgnoreCase(name, key)) return @field(vaxis.Key, key);
        }
        const view = std.unicode.Utf8View.init(name) catch return error.InvalidKeybindingKey;
        var it = view.iterator();
        const cp = it.nextCodepoint() orelse return error.InvalidKeybindingKey;
        if (it.nextCodepoint() != null or cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return error.InvalidKeybindingKey;
        return if (cp >= 'A' and cp <= 'Z') cp + 0x20 else cp;
    }

    pub fn matches(self: Binding, key: vaxis.Key, bytes: []const u8) bool {
        if (key.matchExact(self.codepoint, self.mods)) return true;
        // 普通终端的部分 Ctrl 组合与 Tab、Enter、Backspace 等按键共用字节。
        if (!self.mods.ctrl or self.mods.shift or self.mods.super or self.mods.alt != key.mods.alt) return false;
        const control: u8 = switch (self.codepoint) {
            'a'...'z' => @intCast(self.codepoint - 0x60),
            '@', ' ' => 0,
            '['...'_' => @intCast(self.codepoint - 0x40),
            '?' => 0x7f,
            else => return false,
        };
        return (bytes.len == 1 and bytes[0] == control) or
            (bytes.len == 2 and bytes[0] == 0x1b and bytes[1] == control);
    }
};

pub const Bindings = struct {
    detach: Binding = .{ .codepoint = '\\', .mods = .{ .alt = true } },
    split_right: Binding = .{ .codepoint = 'd', .mods = .{ .alt = true } },
    split_down: Binding = .{ .codepoint = 'd', .mods = .{ .alt = true, .shift = true } },
    close_pane: Binding = .{ .codepoint = 'w', .mods = .{ .alt = true } },
    zoom_pane: Binding = .{ .codepoint = 'z', .mods = .{ .alt = true } },
    select_all: Binding = .{ .codepoint = 'a', .mods = .{ .alt = true } },
    copy_selection: Binding = .{ .codepoint = 'c', .mods = .{ .alt = true } },
    focus_left: Binding = .{ .codepoint = vaxis.Key.left, .mods = .{ .alt = true } },
    focus_right: Binding = .{ .codepoint = vaxis.Key.right, .mods = .{ .alt = true } },
    focus_up: Binding = .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } },
    focus_down: Binding = .{ .codepoint = vaxis.Key.down, .mods = .{ .alt = true } },
    resize_left: Binding = .{ .codepoint = vaxis.Key.left, .mods = .{ .alt = true, .shift = true } },
    resize_right: Binding = .{ .codepoint = vaxis.Key.right, .mods = .{ .alt = true, .shift = true } },
    resize_up: Binding = .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true, .shift = true } },
    resize_down: Binding = .{ .codepoint = vaxis.Key.down, .mods = .{ .alt = true, .shift = true } },
    shrink_left: Binding = .{ .codepoint = vaxis.Key.left, .mods = .{ .alt = true, .ctrl = true } },
    shrink_right: Binding = .{ .codepoint = vaxis.Key.right, .mods = .{ .alt = true, .ctrl = true } },
    shrink_up: Binding = .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true, .ctrl = true } },
    shrink_down: Binding = .{ .codepoint = vaxis.Key.down, .mods = .{ .alt = true, .ctrl = true } },
    focus_0: Binding = .{ .codepoint = '0', .mods = .{ .alt = true } },
    focus_1: Binding = .{ .codepoint = '1', .mods = .{ .alt = true } },
    focus_2: Binding = .{ .codepoint = '2', .mods = .{ .alt = true } },
    focus_3: Binding = .{ .codepoint = '3', .mods = .{ .alt = true } },
    focus_4: Binding = .{ .codepoint = '4', .mods = .{ .alt = true } },
    focus_5: Binding = .{ .codepoint = '5', .mods = .{ .alt = true } },
    focus_6: Binding = .{ .codepoint = '6', .mods = .{ .alt = true } },
    focus_7: Binding = .{ .codepoint = '7', .mods = .{ .alt = true } },
    focus_8: Binding = .{ .codepoint = '8', .mods = .{ .alt = true } },
    focus_9: Binding = .{ .codepoint = '9', .mods = .{ .alt = true } },
    workspace_select: Binding = .{ .codepoint = 's', .mods = .{ .alt = true } },
    workspace_previous: Binding = .{ .codepoint = '[', .mods = .{ .alt = true } },
    workspace_next: Binding = .{ .codepoint = ']', .mods = .{ .alt = true } },

    fn action(self: Bindings, event: vaxis.Event, bytes: []const u8) ?Action {
        if (event != .key_press) return null;
        inline for (std.enums.values(Action)) |candidate| {
            if (@field(self, @tagName(candidate)).matches(event.key_press, bytes)) return candidate;
        }
        return null;
    }
};

pub const Decoder = struct {
    parser: vaxis.Parser = .{},

    pub fn decode(self: *Decoder, bytes: []const u8) !vaxis.Parser.Result {
        var decoded = try self.decodeKey(bytes);
        if (decoded.event) |*event| {
            if (event.* == .key_press) {
                const key = &event.key_press;
                if (key.codepoint >= 'A' and key.codepoint <= 'Z') {
                    key.codepoint += 0x20;
                    const implicit_shift = bytes.len == 1 or (bytes.len == 2 and bytes[0] == 0x1b);
                    if (implicit_shift and !key.mods.caps_lock) key.mods.shift = true;
                }
            }
        }
        return decoded;
    }

    fn decodeKey(self: *Decoder, bytes: []const u8) !vaxis.Parser.Result {
        if (std.mem.eql(u8, bytes, "\x1bOM")) {
            return .{ .n = bytes.len, .event = .{ .key_press = .{ .codepoint = vaxis.Key.kp_enter } } };
        }
        if (bytes.len == 1 and bytes[0] >= 0x1c and bytes[0] <= 0x1f) {
            return .{ .n = 1, .event = .{ .key_press = .{
                .codepoint = bytes[0] + 0x40,
                .mods = .{ .ctrl = true },
            } } };
        }
        if (bytes[0] != 0x1b) {
            const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{ .n = 1, .event = null };
            if (bytes.len < length) return .{ .n = 0, .event = null };
            if (!std.unicode.utf8ValidateSlice(bytes[0..length])) return .{ .n = length, .event = null };
        } else if (bytes.len > 1 and std.mem.indexOfScalar(u8, "OPX[]^_", bytes[1]) == null) {
            var decoded = try self.decodeKey(bytes[1..]);
            if (decoded.n == 0) return decoded;
            decoded.n += 1;
            if (decoded.event) |*event| {
                if (event.* == .key_press) event.key_press.mods.alt = true;
            }
            return decoded;
        }
        const decoded = try self.parser.parse(bytes, null);
        // Ghostty 提供 xterm modifyOtherKeys 的 CSI 参数解码。
        if (decoded.event == null and decoded.n != 0 and std.mem.startsWith(u8, bytes, "\x1b[") and std.mem.endsWith(u8, bytes, "~") and std.mem.indexOfScalar(u8, bytes, ':') == null) {
            var parser = vt.Parser.init();
            defer parser.deinit();
            for (bytes) |byte| {
                for (parser.next(byte)) |maybe_action| {
                    const action = maybe_action orelse continue;
                    if (action != .csi_dispatch) continue;
                    const csi = action.csi_dispatch;
                    if (csi.final != '~' or csi.intermediates.len != 0 or csi.params.len != 3 or csi.params[0] != 27) continue;
                    if (csi.params[1] == 0 or csi.params[1] > 256) continue;
                    return .{ .n = bytes.len, .event = .{ .key_press = .{
                        .codepoint = csi.params[2],
                        .mods = @bitCast(@as(u8, @intCast(csi.params[1] - 1))),
                    } } };
                }
            }
            return .{ .n = bytes.len, .event = null };
        }
        return decoded;
    }
};

pub const Input = struct {
    pub const read_size = 4096;
    pub const sequence_timeout_ms = 100;

    decoder: Decoder = .{},
    bindings: Bindings = .{},
    workspace: bool = false,
    named_workspace: bool = false,
    report_events: bool = false,
    pending: [read_size]u8 = undefined,
    pending_len: usize = 0,
    output: [read_size * 2]u8 = undefined,
    output_len: usize = 0,
    deadline: ?i64 = null,
    pasting: bool = false,

    pub const Result = struct { bytes: []const u8, action: ?Action, event: ?vaxis.Event = null, shortcut: []const u8 = "" };

    pub fn nextEvent(self: *Input, input: *[]const u8, now: i64) !Result {
        std.debug.assert(self.report_events and input.len > 0);
        if (self.pasting) return self.readPaste(input);
        // 后续鼠标报告已经开始，先交付单独的 Esc，下一次调用再处理这条报告。
        if (self.pending_len == 1 and self.pending[0] == 0x1b and input.*[0] == 0x1b) return self.expire();
        // 完整的鼠标报告只需交给 Vaxis 一次。跨读取边界的报告沿用已有的输入缓冲。
        if (self.pending_len == 0 and std.mem.startsWith(u8, input.*, "\x1b[<")) {
            const decoded = try self.decoder.parser.parse(input.*, null);
            if (decoded.event) |event| {
                if (event == .mouse) {
                    const bytes = input.*[0..decoded.n];
                    input.* = input.*[decoded.n..];
                    return .{ .bytes = bytes, .event = event, .action = null };
                }
            }
        }
        const byte = input.*[0..1];
        input.* = input.*[1..];
        return self.feed(byte, now);
    }

    // 粘贴期间只有结束标记有语义。直接交付连续字节，跨读取最多暂存标记的前五个字节。
    fn readPaste(self: *Input, input: *[]const u8) Result {
        const end = "\x1b[201~";
        if (self.pending_len == 0) {
            const count = std.mem.indexOfScalar(u8, input.*, end[0]) orelse input.len;
            if (count > 0) {
                const bytes = input.*[0..count];
                input.* = input.*[count..];
                return .{ .bytes = bytes, .action = null };
            }
        }
        while (input.len > 0) {
            if (input.*[0] != end[self.pending_len]) {
                // 当前字节也可能是下一个标记的开头，留给下一轮。
                return .{ .bytes = self.takePending(), .action = null };
            }
            self.pending[self.pending_len] = input.*[0];
            self.pending_len += 1;
            input.* = input.*[1..];
            if (self.pending_len == end.len) {
                self.pasting = false;
                return .{ .bytes = self.takePending(), .action = null, .event = .paste_end };
            }
        }
        return .{ .bytes = "", .action = null };
    }

    pub fn feed(self: *Input, bytes: []const u8, now: i64) !Result {
        std.debug.assert(bytes.len <= read_size);
        self.output_len = 0;
        var remaining = bytes;
        while (remaining.len > 0) {
            if (self.pasting) {
                self.append(self.readPaste(&remaining).bytes);
                continue;
            }
            const byte = remaining[0];
            remaining = remaining[1..];
            const lone_escape = self.pending_len == 1 and self.pending[0] == 0x1b;
            const control_string = self.pending_len >= 2 and self.pending[0] == 0x1b and std.mem.indexOfScalar(u8, "PX]^_", self.pending[1]) != null;
            if (!control_string and self.pending_len != 0 and (byte == 0x1b or (byte < 0x20 and !lone_escape))) {
                if (self.escapeAction()) |action| return .{ .bytes = self.output[0..self.output_len], .action = action, .shortcut = "\x1b" };
                self.flush();
            }
            if (byte == 0x1b and self.pending_len == 0) {
                self.pending[0] = byte;
                self.pending_len = 1;
                continue;
            }
            self.pending[self.pending_len] = byte;
            self.pending_len += 1;
            const decoded = try self.decoder.decode(self.pending[0..self.pending_len]);
            if (decoded.n != 0) {
                if (decoded.event) |event| {
                    switch (event) {
                        .paste_start => self.pasting = true,
                        .paste_end => self.pasting = false,
                        else => {
                            if (self.boundAction(event, self.pending[0..self.pending_len])) |shortcut| {
                                return .{ .bytes = self.output[0..self.output_len], .action = shortcut, .shortcut = self.takePending(), .event = if (self.report_events) event else null };
                            }
                        },
                    }
                    if (self.report_events) {
                        self.flush();
                        return .{ .bytes = self.output[0..self.output_len], .action = null, .event = event };
                    }
                }
                self.flush();
            } else if (self.pending_len == self.pending.len) self.flush();
        }
        self.deadline = if (self.pasting or self.pending_len == 0) null else now + sequence_timeout_ms;
        return .{ .bytes = self.output[0..self.output_len], .action = null };
    }

    pub fn expire(self: *Input) Result {
        // 传统终端用 CSI 和 OSC 的起始字节表示 Alt+[ 和 Alt+]。只在序列超时后再认作按键。
        if (self.named_workspace and !self.pasting and self.pending_len == 2 and self.pending[0] == 0x1b and (self.pending[1] == '[' or self.pending[1] == ']')) {
            const event: vaxis.Event = .{ .key_press = .{ .codepoint = self.pending[1], .mods = .{ .alt = true } } };
            if (self.boundAction(event, self.pending[0..2])) |shortcut| {
                return .{ .bytes = "", .action = shortcut, .event = event, .shortcut = self.takePending() };
            }
        }
        const shortcut = self.escapeAction();
        const event: ?vaxis.Event = if (self.report_events and !self.pasting and self.pending_len == 1 and self.pending[0] == 0x1b) .{ .key_press = .{ .codepoint = vaxis.Key.escape } } else null;
        const bytes = self.takePending();
        return .{ .bytes = if (shortcut == null) bytes else "", .action = shortcut, .event = event, .shortcut = if (shortcut != null) bytes else "" };
    }

    fn escapeAction(self: *Input) ?Action {
        if (self.pasting or self.pending_len != 1 or self.pending[0] != 0x1b) return null;
        return self.boundAction(.{ .key_press = .{ .codepoint = vaxis.Key.escape } }, "\x1b");
    }

    fn boundAction(self: *const Input, event: vaxis.Event, bytes: []const u8) ?Action {
        const shortcut = self.bindings.action(event, bytes) orelse return null;
        if (shortcut.namedOnly() and !self.named_workspace) return null;
        return if (self.workspace == (shortcut != .detach)) shortcut else null;
    }

    pub fn takePending(self: *Input) []const u8 {
        const bytes = self.pending[0..self.pending_len];
        self.pending_len = 0;
        self.deadline = null;
        return bytes;
    }

    fn flush(self: *Input) void {
        const bytes = self.takePending();
        self.append(bytes);
    }

    fn append(self: *Input, bytes: []const u8) void {
        @memcpy(self.output[self.output_len..][0..bytes.len], bytes);
        self.output_len += bytes.len;
    }
};

pub fn encodeKey(writer: *std.Io.Writer, key: vaxis.Key, released: bool, term: *vt.Terminal) !void {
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

test "keyboard encodings produce consistent shortcut events" {
    var decoder: Decoder = .{};
    for ([_][]const u8{ "\x10", "\x1b[112;5u", "\x1b[27;5;112~" }) |bytes| {
        const result = try decoder.decode(bytes);
        try std.testing.expectEqual(bytes.len, result.n);
        try std.testing.expect(result.event.? == .key_press);
        try std.testing.expect(result.event.?.key_press.matchExact('p', .{ .ctrl = true }));
        try std.testing.expectEqual(null, (Bindings{}).action(result.event.?, bytes));
    }
    const released = try decoder.decode("\x1b[92;3:3u");
    try std.testing.expect(released.event.? == .key_release);
    try std.testing.expectEqual(null, (Bindings{}).action(released.event.?, "\x1b[92;3:3u"));
}

test "workspace mouse reports survive every read boundary before release and a shortcut" {
    const drag = "\x1b[<32;102;8M";
    const release = "\x1b[<0;102;8m";
    const bytes = drag ++ release ++ "\x1bd";
    for (0..drag.len + 1) |split| {
        var keys: Input = .{ .workspace = true, .report_events = true };
        var count: usize = 0;
        for ([_][]const u8{ bytes[0..split], bytes[split..] }) |part| {
            var remaining = part;
            while (remaining.len > 0) {
                const result = try keys.nextEvent(&remaining, 0);
                const event = result.event orelse {
                    try std.testing.expectEqual(0, result.bytes.len);
                    continue;
                };
                switch (count) {
                    0, 1 => {
                        try std.testing.expect(event == .mouse);
                        try std.testing.expect(if (count == 0) event.mouse.type == .drag else event.mouse.type == .release);
                        try std.testing.expectEqual(101, event.mouse.col);
                        try std.testing.expectEqualStrings(if (count == 0) drag else release, result.bytes);
                    },
                    2 => try std.testing.expectEqual(Action.split_right, result.action.?),
                    else => return error.UnexpectedEvent,
                }
                count += 1;
            }
        }
        try std.testing.expectEqual(3, count);
        try std.testing.expectEqual(null, keys.deadline);
    }
}

test "workspace preserves mouse escape sequences inside a bracketed paste" {
    var keys: Input = .{ .workspace = true, .report_events = true };
    const drag = "\x1b[<32;102;8M";
    var remaining: []const u8 = "\x1b[200~" ++ drag ++ "\x1b[201~";
    var pasted: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer pasted.deinit();
    while (remaining.len > 0) {
        const result = try keys.nextEvent(&remaining, 0);
        if (result.event) |event| {
            try std.testing.expect(event == .paste_start or event == .paste_end);
        } else try pasted.writer.writeAll(result.bytes);
    }
    try std.testing.expectEqualStrings(drag, pasted.written());
    try std.testing.expect(!keys.pasting);
}

test "paste bypasses key decoding at every read boundary, including false terminators" {
    const start = "\x1b[200~";
    const end = "\x1b[201~";
    const body = "\x1bd\x1b\\中文\x1b[20\x1b[200~\x1b[201X\xff\x00\x1b";
    const packet = start ++ body ++ end;
    for (0..packet.len + 1) |split| {
        var keys: Input = .{ .workspace = true, .report_events = true };
        var client: Input = .{};
        var forwarded: [packet.len]u8 = undefined;
        var raw = std.Io.Writer.fixed(&forwarded);
        var pasted: [body.len]u8 = undefined;
        var text = std.Io.Writer.fixed(&pasted);
        var events: usize = 0;
        for ([_][]const u8{ packet[0..split], packet[split..] }) |chunk| {
            const result = try client.feed(chunk, 0);
            try std.testing.expectEqual(null, result.action);
            try raw.writeAll(result.bytes);
            var remaining = chunk;
            while (remaining.len != 0) {
                const item = try keys.nextEvent(&remaining, 0);
                try std.testing.expectEqual(null, item.action);
                if (item.event) |event| {
                    try std.testing.expect(if (events == 0) event == .paste_start else event == .paste_end);
                    events += 1;
                } else try text.writeAll(item.bytes);
            }
            if (keys.pasting) try std.testing.expectEqual(null, keys.deadline);
        }
        try std.testing.expectEqual(2, events);
        try std.testing.expectEqualStrings(packet, raw.buffered());
        try std.testing.expectEqualStrings(body, text.buffered());
        try std.testing.expect(!keys.pasting and !client.pasting);
        try std.testing.expectEqual(Action.detach, (try client.feed("\x1b\\", 0)).action.?);
    }
}

test "workspace shortcuts leave plain panes and terminal replies intact" {
    for ([_][]const u8{ "\x1bs", "\x1b[91;3u", "\x1b[93;3u" }, [_]Action{ .workspace_select, .workspace_previous, .workspace_next }) |bytes, action| {
        var named: Input = .{ .workspace = true, .named_workspace = true };
        var plain: Input = .{ .workspace = true };
        try std.testing.expectEqual(action, (try named.feed(bytes, 0)).action.?);
        const passthrough = try plain.feed(bytes, 0);
        try std.testing.expectEqual(null, passthrough.action);
        try std.testing.expectEqualStrings(bytes, passthrough.bytes);
    }
    for ([_][]const u8{ "\x1b[", "\x1b]" }, [_]Action{ .workspace_previous, .workspace_next }) |bytes, action| {
        var named: Input = .{ .workspace = true, .named_workspace = true };
        var plain: Input = .{ .workspace = true };
        try std.testing.expectEqual(null, (try named.feed(bytes, 0)).action);
        try std.testing.expectEqual(null, (try plain.feed(bytes, 0)).action);
        try std.testing.expectEqual(action, named.expire().action.?);
        try std.testing.expectEqualStrings(bytes, plain.expire().bytes);
    }
    for ([_][]const u8{ "\x1b[A", "\x1b]11;rgb:aaaa/bbbb/cccc\x1b\\", "\x1b[200~\x1bs\x1b[\x1b]\x1b[201~" }) |packet| {
        var named: Input = .{ .workspace = true, .named_workspace = true };
        _ = try named.feed(packet[0..2], 0);
        const result = try named.feed(packet[2..], 1);
        try std.testing.expectEqual(null, result.action);
        try std.testing.expectEqualStrings(packet, result.bytes);
        try std.testing.expectEqual(null, named.deadline);
    }
}
