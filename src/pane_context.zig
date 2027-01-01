const std = @import("std");
const sys = @import("sys.zig");
const config = @import("config.zig");
const c = sys.c;
const keyboard = @import("keyboard.zig");

pub const variable = "IMX_PANE";
pub const readonly_variable = "IMX_PANE_READ_ONLY";
pub const workspace_variable = "IMX_WORKSPACE";
// 普通分屏同样使用 IMX_WORKSPACE 进行配置重载。只有命名布局需要连接回报稳定 ID。
pub const binding_variable = "IMX_PANE_BINDING";
pub const State = struct {
    session: []const u8,
    directory: []const u8,
    detach: keyboard.Binding,
    read_only: bool = false,
    reloadable: bool = false,
    session_id: ?[]const u8 = null,
    requested_read_only: bool = false,
};
pub const Options = struct { keybindings: keyboard.Bindings, mouse_enabled: bool };

pub fn supportsReadOnly() bool {
    return config.env(variable) == null or std.mem.eql(u8, config.env(readonly_variable) orelse "", "1");
}

pub fn address(name: []const u8) !struct { value: c.struct_sockaddr_un, length: c.socklen_t } {
    var value = std.mem.zeroes(c.struct_sockaddr_un);
    if (name.len == 0 or name.len + 1 > value.sun_path.len) return error.InvalidPaneAddress;
    value.sun_family = c.AF_UNIX;
    @memcpy(value.sun_path[1..][0..name.len], name);
    return .{ .value = value, .length = @intCast(@offsetOf(c.struct_sockaddr_un, "sun_path") + 1 + name.len) };
}

pub fn listen(name: []const u8) !c_int {
    const endpoint = try address(name);
    const fd = try sys.check(c.socket(c.AF_UNIX, c.SOCK_SEQPACKET | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0), "socket(pane)");
    errdefer sys.close(fd);
    _ = try sys.check(c.bind(fd, @ptrCast(&endpoint.value), endpoint.length), "bind(pane)");
    _ = try sys.check(c.listen(fd, 4), "listen(pane)");
    return fd;
}

pub fn connect() !?c_int {
    const name = config.env(variable) orelse return null;
    const endpoint = try address(name);
    const fd = try sys.check(c.socket(c.AF_UNIX, c.SOCK_SEQPACKET | c.SOCK_CLOEXEC, 0), "socket(pane context)");
    errdefer sys.close(fd);
    _ = try sys.check(c.connect(fd, @ptrCast(&endpoint.value), endpoint.length), "connect(pane context)");
    return fd;
}

pub fn send(allocator: std.mem.Allocator, fd: c_int, state: State) !void {
    if (state.read_only and !supportsReadOnly()) return error.ReadOnlyUnsupportedByWorkspace;
    const bytes = if (state.session_id != null)
        try std.json.Stringify.valueAlloc(allocator, state, .{})
    else if (config.env(workspace_variable) != null)
        try std.json.Stringify.valueAlloc(allocator, .{ .session = state.session, .directory = state.directory, .detach = state.detach, .read_only = state.read_only, .reloadable = true }, .{})
    else if (supportsReadOnly())
        try std.json.Stringify.valueAlloc(allocator, .{ .session = state.session, .directory = state.directory, .detach = state.detach, .read_only = state.read_only }, .{})
    else
        try std.json.Stringify.valueAlloc(allocator, .{ .session = state.session, .directory = state.directory, .detach = state.detach }, .{});
    defer allocator.free(bytes);
    try sys.writeAll(fd, bytes, true);
}
