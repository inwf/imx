const std = @import("std");
const sys = @import("sys.zig");
const config = @import("config.zig");
const client = @import("client.zig");
const connection = @import("connection.zig");
const protocol = @import("protocol.zig");
const registry = @import("registry.zig");
const uninstall = @import("uninstall.zig");
const update = @import("update.zig");
const settings = @import("settings.zig");
const shell = @import("shell.zig");
const completion = @import("completion.zig");
const sessions = @import("sessions.zig");
const cli = @import("cli.zig");
const identity = @import("session_identity.zig");
const pane = @import("pane_context.zig");
const version = @import("build_options").version;
pub const std_options: std.Options = .{ .log_level = .err };

pub fn main(init: std.process.Init.Minimal) void {
    execute(init) catch |err| {
        if (err != error.RequestFailed) {
            var buffer: [512]u8 = undefined;
            const message = std.fmt.bufPrint(&buffer, "imx: {s}\n", .{@errorName(err)}) catch unreachable;
            sys.writeAll(2, message, false) catch {};
        }
        std.process.exit(1);
    };
}

fn execute(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.c_allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const args = try init.args.toSlice(arena.allocator());
    var threaded = std.Io.Threaded.init(allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing, .environ = init.environ });
    defer threaded.deinit();
    const io = threaded.io();
    if (args.len > 1 and std.mem.eql(u8, args[1], "__complete")) {
        if (args.len != 4) return error.InvalidArguments;
        return completion.run(allocator, io, args[2], args[3]);
    }
    const managed = if (args.len > 1 and std.mem.eql(u8, args[1], "__workspace")) try workspaceRequest(args[2..]) else null;
    var invocation: cli.Invocation = if (managed) |request| .{
        .command = if (request.mode.readOnly()) .read else .attach,
        .name = if (request.mode == .new) "" else if (request.mode.byId()) try identity.resolve(arena.allocator(), request.expected_id) else args[3],
    } else switch (try cli.parse(allocator, args[1..])) {
        .help => |target| return cli.help(allocator, target),
        .version => return sys.writeAll(1, "imx " ++ version ++ "\n", false),
        .run => |value| value,
    };
    var selected: ?[]u8 = null;
    defer if (selected) |name| allocator.free(name);
    if (invocation.command == .select) {
        var preferences = try settings.load(allocator, io, .{});
        defer preferences.deinit(allocator);
        selected = try @import("select.zig").run(allocator, io, init.environ, preferences.mouse_enabled);
        invocation = .{ .command = .attach, .name = selected orelse return };
    }
    const tag: protocol.Tag = switch (invocation.command) {
        .uninstall => return uninstall.run(allocator, io, args[0]),
        .update => return update.run(allocator, io, init.environ, invocation.update_mode),
        .reload => return @import("reload.zig").run(allocator, io),
        .ws => return @import("workspace_commands.zig").run(allocator, io, init.environ, invocation),
        .attach, .read => .attach,
        .list, .ls => .list,
        .cat => .cat,
        .detach => .detach,
        .kill => .kill,
        .rename => .rename,
        .help, .select => unreachable,
    };
    const read_only = invocation.command == .read;
    const source = if (tag == .attach or tag == .detach or invocation.rename_current) try identity.current(arena.allocator()) else null;
    const name = if (tag == .detach or invocation.rename_current) source orelse return cli.fail(allocator, "Run 'imx {s}' inside a session (NotInsideSession).", .{@tagName(invocation.command)}) else invocation.name;
    const new_shell = managed != null and managed.?.mode == .new;
    if (tag != .list and !new_shell) config.validateName(name) catch |err| return cli.fail(allocator, "Invalid session name '{s}': use 1-64 ASCII letters, digits, dots, underscores or hyphens; '.' and '..' are reserved ({s}).", .{ name, @errorName(err) });
    if (invocation.new_name) |value| config.validateName(value) catch |err| return cli.fail(allocator, "Invalid session name '{s}': use 1-64 ASCII letters, digits, dots, underscores or hyphens; '.' and '..' are reserved ({s}).", .{ value, @errorName(err) });
    if (tag == .attach) {
        if (sys.c.isatty(0) == 0 or sys.c.isatty(1) == 0) return error.TerminalRequired;
        _ = try sys.Size.get(0);
    }
    var preferences = if (tag == .attach or tag == .list) try settings.load(allocator, io, .{}) else settings.Settings{};
    defer preferences.deinit(allocator);
    var records = try registry.Registry.init(allocator, io, false);
    defer records.deinit();
    if (preferences.file_missing) preferences = try settings.load(allocator, io, .{ .create_default = true });
    // 普通窗格和命名会话使用不同的环境变量。两者内部以及管道中都保留会话列表。
    const plain_shell = args.len == 1 and sys.c.isatty(0) != 0 and sys.c.isatty(1) != 0 and
        config.env(identity.variable) == null and config.env("IMX_SESSION") == null and config.env(pane.workspace_variable) == null;
    if ((plain_shell or (tag == .attach and source == null)) and config.env(pane.variable) == null) {
        try records.unlock();
        return @import("workspace.zig").run(allocator, io, init.environ, if (plain_shell) null else name, preferences, read_only);
    }
    // 恢复已有窗格不需要修改 shell 初始化文件，也无需争用集成锁。
    if (tag == .attach and !read_only and (managed == null or new_shell)) {
        try records.lockIntegration();
        try shell.synchronize(allocator, io, &records, preferences.show_session, config.env("SHELL") orelse "/bin/sh");
    }
    var root = try config.Config.init(allocator, io);
    defer root.deinit();
    try records.register(io, root.dir_fd);
    records.finishSetup();
    if (tag == .list) {
        if (try root.connect()) |legacy| {
            defer sys.close(legacy);
            return client.command(allocator, legacy, tag, name, preferences.createdFormat());
        }
        return sessions.list(allocator, io, &root, preferences.createdFormat(), null);
    }
    if (tag == .attach) {
        if (source) |current| {
            try config.validateName(current);
            if (std.mem.eql(u8, current, name) and !read_only) return;
            return client.switchSession(allocator, io, &root, current, name, read_only);
        }
    }
    var name_buffer: [64]u8 = undefined;
    const fresh = if (new_shell) try connection.newShell(allocator, io, &root, &name_buffer) else null;
    const fd = if (fresh) |endpoint| endpoint.fd else try connection.open(allocator, io, &root, name, tag == .attach and !read_only and managed == null);
    if (tag == .attach) return client.attach(allocator, io, init.environ, fd, if (fresh) |endpoint| endpoint.name else name, &root, &records, preferences, read_only, managed);
    defer sys.close(fd);
    if (tag == .rename) {
        const payload = try std.json.Stringify.valueAlloc(arena.allocator(), protocol.Rename{ .name = name, .new_name = invocation.new_name.?, .expected_id = if (invocation.rename_current) config.env(identity.variable) else null }, .{});
        return client.command(allocator, fd, tag, payload, preferences.createdFormat());
    }
    if (tag == .detach) if (config.env(identity.variable)) |id| {
        const payload = try std.json.Stringify.valueAlloc(arena.allocator(), protocol.SessionTarget{ .name = name, .expected_id = id }, .{});
        return client.command(allocator, fd, .detach_current, payload, preferences.createdFormat());
    };
    return client.command(allocator, fd, tag, name, preferences.createdFormat());
}

fn workspaceRequest(args: []const [:0]const u8) !protocol.WorkspaceAttach {
    if (args.len == 0 or config.env(pane.variable) == null or config.env(pane.workspace_variable) == null or
        config.env(identity.variable) != null or config.env("IMX_SESSION") != null) return error.InvalidArguments;
    const mode = std.meta.stringToEnum(protocol.WorkspaceAttach.Mode, args[0]) orelse return error.InvalidArguments;
    if (mode == .switch_session or args.len != @as(usize, if (mode == .new) 1 else 2)) return error.InvalidArguments;
    return .{ .mode = mode, .expected_id = if (mode.byId()) args[1] else "" };
}

test {
    _ = @import("keyboard.zig");
    _ = @import("terminal.zig");
    _ = @import("protocol.zig");
    _ = @import("settings.zig");
    _ = @import("update.zig");
    _ = @import("pane_render.zig");
    _ = @import("pane_layout.zig");
    _ = @import("workspace_store.zig");
    _ = @import("workspace.zig");
    _ = @import("preview.zig");
}
