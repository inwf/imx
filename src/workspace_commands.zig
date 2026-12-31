const std = @import("std");
const cli = @import("cli.zig");
const config = @import("config.zig");
const context = @import("pane_context.zig");
const identity = @import("session_identity.zig");
const reload = @import("reload.zig");
const settings = @import("settings.zig");
const store = @import("workspace_store.zig");
const sys = @import("sys.zig");

pub const current = "ws-current";
pub const leave = "ws-leave";
pub const takeover = "ws-takeover:";
pub const release = "ws-release:";
pub const open = "ws-open:";

pub fn request(allocator: std.mem.Allocator, address: []const u8, command: []const u8) !void {
    const reply = try reload.exchange(allocator, address, command);
    defer allocator.free(reply);
    if (!std.mem.eql(u8, reply, "ok")) {
        try sys.writeAll(2, reply, false);
        return error.RequestFailed;
    }
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, invocation: cli.Invocation) !void {
    const name = invocation.name;
    const inside = config.env(context.workspace_variable) != null or config.env(identity.variable) != null or config.env("IMX_SESSION") != null;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    switch (invocation.ws_action) {
        .list => {
            // 同一个会话可能出现在多个工作区。向当前连接的界面查询，不能从会话名推断。
            const address = if (inside) reload.destination(memory, io) catch null else null;
            const reply = if (address) |value| reload.exchange(memory, value, current) catch null else null;
            const active = if (reply) |text| if (std.mem.startsWith(u8, text, "name:")) text[5..] else null else null;
            return store.printList(allocator, io, active);
        },
        .rename => return store.rename(allocator, io, name, invocation.new_name.?),
        .remove => return store.remove(allocator, io, name),
        .leave, .open, .takeover => {},
    }
    if (inside) {
        const address = try reload.destination(memory, io);
        const command = switch (invocation.ws_action) {
            .open => try std.mem.concat(memory, u8, &.{ open, name }),
            .takeover => try std.mem.concat(memory, u8, &.{ takeover, name }),
            .leave => leave,
            else => unreachable,
        };
        return request(allocator, address, command);
    }
    if (name.len == 0) return error.NotInsideWorkspace;
    if (sys.c.isatty(0) == 0 or sys.c.isatty(1) == 0) return error.TerminalRequired;
    _ = try sys.Size.get(0);
    var prefs = try settings.load(allocator, io, .{ .create_default = true });
    defer prefs.deinit(allocator);
    return @import("workspace.zig").runNamed(allocator, io, environ, name, prefs, invocation.ws_action == .takeover);
}
