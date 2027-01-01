const std = @import("std");
const sys = @import("sys.zig");
const c = sys.c;
const config = @import("config.zig");
const layout_engine = @import("pane_layout.zig");
const identity = @import("session_identity.zig");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

const max_bytes = 1024 * 1024;
const current_version = 1;

pub fn validateName(name: []const u8) !void {
    config.validateName(name) catch return error.InvalidWorkspaceName;
    if (std.meta.stringToEnum(@import("cli.zig").WorkspaceVerb, name) != null) return error.InvalidWorkspaceName;
}

pub const Pane = struct {
    number: usize,
    session_id: ?[]const u8 = null,
    session: []const u8 = "",
    read_only: bool = false,
};

pub const Snapshot = struct {
    version: u8,
    updated: i64,
    focus: usize,
    panes: []const Pane,
    geometry: layout_engine.Reference,

    fn validate(self: Snapshot) !void {
        if (self.version != current_version) return error.UnsupportedWorkspaceVersion;
        if (self.panes.len != self.geometry.boxes.len or self.updated < 0 or self.updated > 253402300799) return error.InvalidWorkspace;
        if (self.panes.len == 0) {
            if (self.focus != 0) return error.InvalidWorkspace;
            return;
        }
        try self.geometry.validate();
        var numbers = std.StaticBitSet(layout_engine.max_panes).empty;
        for (self.panes) |pane| {
            if (pane.number >= layout_engine.max_panes or numbers.isSet(pane.number)) return error.InvalidWorkspace;
            numbers.set(pane.number);
            if (pane.session.len > 0) config.validateName(pane.session) catch return error.InvalidWorkspace;
            if (pane.session_id) |id| {
                if (id.len != 32) return error.InvalidWorkspace;
                for (id) |byte| if (!std.ascii.isHex(byte)) return error.InvalidWorkspace;
            }
        }
        if (self.focus >= layout_engine.max_panes or !numbers.isSet(self.focus)) return error.InvalidWorkspace;
    }

    pub fn layout(self: Snapshot, allocator: Allocator, size: sys.Size, gap: [2]u16) !layout_engine.Layout {
        if (self.panes.len == 0) return layout_engine.Layout.init(allocator, size, gap);
        return self.geometry.restore(allocator, size, gap);
    }
};

fn path(allocator: Allocator) ![:0]u8 {
    const state = config.env("XDG_STATE_HOME") orelse "";
    if (state.len > 0) {
        if (!std.fs.path.isAbsolute(state)) return error.StatePathMustBeAbsolute;
        return std.fmt.allocPrintSentinel(allocator, "{s}/imx", .{state}, 0);
    }
    const home = config.env("HOME") orelse return error.HomeNotSet;
    if (!std.fs.path.isAbsolute(home)) return error.HomeMustBeAbsolute;
    return std.fmt.allocPrintSentinel(allocator, "{s}/.local/state/imx", .{home}, 0);
}

fn directory(allocator: Allocator, io: std.Io, create: bool) !?c_int {
    const parent = try path(allocator);
    defer allocator.free(parent);
    if (create) _ = try std.Io.Dir.cwd().createDirPathStatus(io, parent, .fromMode(0o700));
    const flags = c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC | c.O_RDONLY;
    const base = c.open(parent, flags);
    if (base < 0) {
        if (!create and c.__errno_location().* == c.ENOENT) return null;
        return sys.failure("open(imx state)");
    }
    defer sys.close(base);
    const parent_stat = try sys.stat(base);
    if (parent_stat.uid != c.getuid() or parent_stat.mode & 0o077 != 0) return error.UnsafeStateDirectory;
    if (create and c.mkdirat(base, "workspaces", @as(c_uint, 0o700)) < 0 and c.__errno_location().* != c.EEXIST) return sys.failure("mkdir(workspaces)");
    const fd = c.openat(base, "workspaces", flags);
    if (fd < 0) {
        if (!create and c.__errno_location().* == c.ENOENT) return null;
        return sys.failure("open(workspaces)");
    }
    errdefer sys.close(fd);
    const stat = try sys.stat(fd);
    if (stat.uid != c.getuid() or stat.mode & 0o077 != 0) return error.UnsafeWorkspaceDirectory;
    return fd;
}

fn workspaceFile(dir: c_int, name: []const u8, kind: enum { json, lock, create_lock }) !?c_int {
    var buffer: [80]u8 = undefined;
    const basename = try std.fmt.bufPrintSentinel(&buffer, "{s}.{s}", .{ name, if (kind == .json) "json" else "lock" }, 0);
    const flags: c_int = switch (kind) {
        .json => c.O_RDONLY,
        .lock => c.O_RDWR,
        .create_lock => c.O_RDWR | c.O_CREAT,
    };
    const fd = c.openat(dir, basename, flags | c.O_NOFOLLOW | c.O_CLOEXEC | c.O_NONBLOCK, @as(c_uint, 0o600));
    if (fd < 0) {
        if (c.__errno_location().* == c.ENOENT and kind != .create_lock) return null;
        if (c.__errno_location().* == c.ELOOP) return error.UnsafeWorkspaceFile;
        return sys.failure("open(workspace)");
    }
    errdefer sys.close(fd);
    const stat = try sys.stat(fd);
    // 读取期间另一个进程可能原子替换了文件，此时打开的旧版本已无目录项。
    if (stat.uid != c.getuid() or stat.mode & 0o077 != 0 or stat.mode & c.S_IFMT != c.S_IFREG or stat.nlink > 1 or
        (kind != .json and stat.size != 0)) return error.UnsafeWorkspaceFile;
    return fd;
}

fn readSnapshot(allocator: Allocator, dir: c_int, name: []const u8) !?std.json.Parsed(Snapshot) {
    const fd = (try workspaceFile(dir, name, .json)) orelse return null;
    defer sys.close(fd);
    const len = (try sys.stat(fd)).size;
    if (len == 0 or len > max_bytes) return error.InvalidWorkspace;
    const buffer = try allocator.alloc(u8, @intCast(len));
    defer allocator.free(buffer);
    try sys.readExact(fd, buffer);
    const parsed = std.json.parseFromSlice(Snapshot, allocator, buffer, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidWorkspace,
    };
    errdefer parsed.deinit();
    try parsed.value.validate();
    return parsed;
}

// 所有编辑者的锁都从 0 开始，锁长记录编辑者 PID。另一区域按连接占用一个字节，
// 内核在进程退出时释放 OFD 锁，列举在线客户端无需维护可能过期的计数或 PID 文件。
const client_base: i64 = 1 << 32;
fn record(start: i64, length: i64) c.struct_flock {
    return .{ .l_type = c.F_WRLCK, .l_whence = c.SEEK_SET, .l_start = start, .l_len = length, .l_pid = 0 };
}

fn tryLock(fd: c_int, start: i64, length: i64) !bool {
    var lock = record(start, length);
    if (c.fcntl(fd, c.F_OFD_SETLK, &lock) == 0) return true;
    if (c.__errno_location().* == c.EAGAIN or c.__errno_location().* == c.EACCES) return false;
    return sys.failure("fcntl(lock workspace)");
}

fn query(fd: c_int, start: i64, length: i64) !?c.struct_flock {
    var lock = record(start, length);
    _ = try sys.check(c.fcntl(fd, c.F_OFD_GETLK, &lock), "fcntl(query workspace)");
    return if (lock.l_type == c.F_UNLCK) null else lock;
}

fn clientCount(dir: c_int, name: []const u8) !usize {
    const fd = (try workspaceFile(dir, name, .lock)) orelse return 0;
    defer sys.close(fd);
    var count: usize = 0;
    var slot = client_base;
    // GETLK 可返回任一冲突锁，缩小范围找到第一个占用的槽，跳过已断开的连接。
    while (try query(fd, slot, 0)) |conflict| {
        var lock = conflict;
        while (lock.l_start > slot) lock = (try query(fd, slot, lock.l_start - slot)) orelse break;
        if (lock.l_len != 1 or lock.l_start < slot or lock.l_start == std.math.maxInt(i64)) return error.InvalidWorkspaceLock;
        count += 1;
        slot = lock.l_start + 1;
    }
    return count;
}

fn lockDirectory(fd: c_int, exclusive: bool) !void {
    const kind: c_int = if (exclusive) c.LOCK_EX else c.LOCK_SH;
    if (c.flock(fd, kind | c.LOCK_NB) != 0) {
        if (c.__errno_location().* == c.EAGAIN) return error.WorkspaceBusy;
        return sys.failure("flock(workspace directory)");
    }
}

pub fn open(allocator: Allocator, io: std.Io, name: []const u8) !*Store {
    try validateName(name);
    return openIn(allocator, io, name, (try directory(allocator, io, true)).?, .create);
}

pub fn openExisting(allocator: Allocator, io: std.Io, name: []const u8) !*Store {
    try validateName(name);
    const dir = (try directory(allocator, io, false)) orelse return error.WorkspaceNotFound;
    return openIn(allocator, io, name, dir, .existing);
}

fn openIn(allocator: Allocator, io: std.Io, name: []const u8, dir: c_int, mode: enum { create, existing }) !*Store {
    errdefer sys.close(dir);
    // 只在注册连接时持有目录共享锁，防止重命名或删除使新连接锁住已移除的文件。
    try lockDirectory(dir, false);
    defer _ = c.flock(dir, c.LOCK_UN);
    if (mode == .existing) {
        const snapshot = (try workspaceFile(dir, name, .json)) orelse return error.WorkspaceNotFound;
        sys.close(snapshot);
    }
    const fd = (try workspaceFile(dir, name, .create_lock)).?;
    errdefer sys.close(fd);
    var slot = client_base;
    while (!try tryLock(fd, slot, 1)) {
        const conflict = (try query(fd, slot, 1)) orelse continue;
        if (conflict.l_len != 1 or conflict.l_start != slot or slot == std.math.maxInt(i64)) return error.WorkspaceBusy;
        slot += 1;
    }
    const editor = try tryLock(fd, 0, c.getpid());
    const result = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(result) != .SUCCESS) return error.WorkspaceNotificationFailed;
    const error_fd: c_int = @intCast(result);
    errdefer sys.close(error_fd);
    const store = try allocator.create(Store);
    errdefer allocator.destroy(store);
    store.* = .{
        .allocator = allocator,
        .io = io,
        .dir = dir,
        .lock = fd,
        .error_fd = error_fd,
        .read_only = !editor,
        .name = try allocator.dupe(u8, name),
    };
    return store;
}

pub const Store = struct {
    allocator: Allocator,
    io: std.Io,
    name: []const u8,
    dir: c_int,
    lock: c_int,
    read_only: bool,
    error_fd: c_int,

    // 队列只保留最新的完整快照。写入和 fsync 均在锁外进行，慢磁盘不会阻塞渲染。
    worker: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    stopping: bool = false,
    writing: bool = false,
    pending: ?[]u8 = null,
    retry: ?[]u8 = null,
    failure: ?anyerror = null,

    // 切换前已提交布局。后台工作区保留编辑锁，下一次保存时再启动写入线程。
    pub fn stopWriter(self: *Store) void {
        if (self.worker) |worker| {
            self.mutex.lockUncancelable(self.io);
            self.stopping = true;
            self.condition.signal(self.io);
            self.mutex.unlock(self.io);
            worker.join();
            self.worker = null;
            self.stopping = false;
        }
    }

    pub fn deinit(self: *Store) void {
        self.stopWriter();
        if (self.retry) |bytes| self.allocator.free(bytes);
        sys.close(self.error_fd);
        sys.close(self.lock);
        sys.close(self.dir);
        self.allocator.free(self.name);
        self.allocator.destroy(self);
    }

    pub fn tryEdit(self: *Store) !bool {
        if (self.read_only) self.read_only = !try tryLock(self.lock, 0, c.getpid());
        return !self.read_only;
    }

    pub fn downgrade(self: *Store) !void {
        if (self.read_only) return;
        try self.flush();
        var lock = record(0, c.getpid());
        lock.l_type = c.F_UNLCK;
        _ = try sys.check(c.fcntl(self.lock, c.F_OFD_SETLK, &lock), "fcntl(release workspace)");
        self.read_only = true;
    }

    pub fn editorAddress(self: *const Store, allocator: Allocator) !?[]u8 {
        if (!self.read_only) return null;
        const lock = (try query(self.lock, 0, 1)) orelse return null;
        if (lock.l_pid != -1 or lock.l_type != c.F_WRLCK or lock.l_start != 0 or lock.l_len <= 0 or lock.l_len > std.math.maxInt(c.pid_t)) return error.InvalidWorkspaceLock;
        return try std.fmt.allocPrint(allocator, "imx-reload-{d}", .{lock.l_len});
    }

    pub fn load(self: *Store, allocator: Allocator) !?std.json.Parsed(Snapshot) {
        try self.flush();
        const loaded = try readSnapshot(allocator, self.dir, self.name);
        if (loaded != null or !self.read_only) return loaded;

        // 观察者等待编辑端首次原子写入布局，不启动本地 shell，也不定时轮询。
        const changes = try sys.check(c.inotify_init1(c.IN_NONBLOCK | c.IN_CLOEXEC), "inotify_init1(workspace)");
        defer sys.close(changes);
        var path_buffer: [64]u8 = undefined;
        const location = try std.fmt.bufPrintSentinel(&path_buffer, "/proc/self/fd/{d}", .{self.dir}, 0);
        _ = try sys.check(c.inotify_add_watch(changes, location, c.IN_MOVED_TO), "inotify_add_watch(workspace)");
        const deadline: sys.Deadline = .{ .at = try sys.monotonicMilliseconds() + 500 };
        var events = [_]c.struct_pollfd{sys.pollFd(changes, true, false)};
        var buffer: [4096]u8 = undefined;
        while (true) {
            // 先注册再检查，覆盖首次读取和注册之间已完成提交的情况。
            if (try readSnapshot(allocator, self.dir, self.name)) |snapshot| return snapshot;
            if (deadline.timeout(try sys.monotonicMilliseconds()) == 0 or !try deadline.poll(&events, "poll(workspace publication)")) return error.WorkspaceBusy;
            _ = try sys.read(changes, &buffer);
        }
    }

    pub fn save(self: *Store, geometry: *const layout_engine.Layout, focus: usize, panes: []const Pane) !void {
        if (self.read_only) return error.WorkspaceReadOnly;
        const reference: layout_engine.Reference = if (panes.len == 0)
            .{ .extent = .{ 0, 0 }, .gap = .{ 0, 0 }, .boxes = &.{} }
        else
            try .capture(self.allocator, geometry);
        defer self.allocator.free(reference.boxes);
        try self.queueSnapshot(reference, focus, panes);
    }

    // 本地 shell 里的 attach 可能在切换后才完成。只替换所属窗格，保留原布局的比例和焦点。
    pub fn updatePane(self: *Store, replacement: Pane) !void {
        if (self.read_only) return error.WorkspaceReadOnly;
        const parsed = try self.load(self.allocator) orelse return error.WorkspaceNotFound;
        defer parsed.deinit();
        const snapshot = parsed.value;
        const panes = try self.allocator.dupe(Pane, snapshot.panes);
        defer self.allocator.free(panes);
        for (panes) |*pane| {
            if (pane.number != replacement.number) continue;
            pane.* = replacement;
            return self.queueSnapshot(snapshot.geometry, snapshot.focus, panes);
        }
        return error.InvalidWorkspace;
    }

    fn queueSnapshot(self: *Store, reference: layout_engine.Reference, focus: usize, panes: []const Pane) !void {
        const snapshot: Snapshot = .{ .version = current_version, .updated = try sys.timestamp(), .focus = focus, .panes = panes, .geometry = reference };
        try snapshot.validate();
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, snapshot, .{});
        errdefer self.allocator.free(bytes);
        if (bytes.len > max_bytes) return error.InvalidWorkspace;
        if (self.worker == null) self.worker = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, writeLoop, .{self});
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.pending) |previous| self.allocator.free(previous);
        if (self.retry) |failed| self.allocator.free(failed);
        self.retry = null;
        self.pending = bytes;
        self.condition.signal(self.io);
    }

    pub fn check(self: *Store) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var signal: u64 = 0;
        if (try sys.read(self.error_fd, std.mem.asBytes(&signal)) != null) {
            if (self.failure) |err| return err;
        }
    }

    pub fn flush(self: *Store) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.writing or self.pending != null) self.condition.waitUncancelable(self.io, &self.mutex);
        // 磁盘空间恢复后，即使布局没有再改变，下次切换或离开也能提交之前失败的快照。
        if (self.retry) |bytes| {
            self.pending = bytes;
            self.retry = null;
            self.condition.signal(self.io);
            while (self.writing or self.pending != null) self.condition.waitUncancelable(self.io, &self.mutex);
        }
        if (self.failure) |err| return err;
    }

    fn writeLoop(self: *Store) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            while (self.pending == null) {
                if (self.stopping) return;
                self.condition.waitUncancelable(self.io, &self.mutex);
            }
            const bytes = self.pending.?;
            self.pending = null;
            self.writing = true;
            self.mutex.unlock(self.io);
            const result = self.persist(bytes);
            self.mutex.lockUncancelable(self.io);
            self.writing = false;
            if (result) |_| {
                self.allocator.free(bytes);
                self.failure = null;
            } else |err| {
                if (self.pending == null) self.retry = bytes else self.allocator.free(bytes);
                self.failure = err;
                const signal: u64 = 1;
                _ = sys.write(self.error_fd, std.mem.asBytes(&signal), false) catch {};
            }
            self.condition.signal(self.io);
        }
    }

    fn persist(self: *Store, bytes: []const u8) !void {
        if (try workspaceFile(self.dir, self.name, .json)) |fd| sys.close(fd);
        var buffer: [80]u8 = undefined;
        const basename = try std.fmt.bufPrint(&buffer, "{s}.json", .{self.name});
        const dir = std.Io.Dir{ .handle = self.dir };
        var file = try dir.createFileAtomic(self.io, basename, .{ .replace = true, .permissions = .fromMode(0o600) });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, bytes);
        try file.file.sync(self.io);
        try file.replace(self.io);
        _ = try sys.check(c.fsync(self.dir), "fsync(workspaces)");
    }
};

pub fn rename(allocator: Allocator, io: std.Io, name: []const u8, target: []const u8) !void {
    try validateName(target);
    return modify(allocator, io, name, target);
}

pub fn remove(allocator: Allocator, io: std.Io, name: []const u8) !void {
    return modify(allocator, io, name, null);
}

fn requireIdle(dir: c_int, name: []const u8) !void {
    const fd = (try workspaceFile(dir, name, .lock)) orelse return;
    defer sys.close(fd);
    if (try query(fd, 0, 0) != null) return error.WorkspaceBusy;
}

fn modify(allocator: Allocator, io: std.Io, name: []const u8, target: ?[]const u8) !void {
    try validateName(name);
    const dir = (try directory(allocator, io, false)) orelse return error.WorkspaceNotFound;
    defer sys.close(dir);
    try lockDirectory(dir, true);
    try requireIdle(dir, name);
    const source = (try workspaceFile(dir, name, .json)) orelse return error.WorkspaceNotFound;
    defer sys.close(source);
    var buffer: [80]u8 = undefined;
    const filename = try std.fmt.bufPrintSentinel(&buffer, "{s}.json", .{name}, 0);
    if (target) |other| {
        if (std.mem.eql(u8, name, other)) return;
        try requireIdle(dir, other);
        var dest: [80]u8 = undefined;
        const destination = try std.fmt.bufPrintSentinel(&dest, "{s}.json", .{other}, 0);
        const result = linux.renameat2(dir, filename, dir, destination, .{ .NOREPLACE = true });
        switch (linux.errno(result)) {
            .SUCCESS => {},
            .EXIST => return error.WorkspaceAlreadyExists,
            else => return error.WorkspaceRenameFailed,
        }
    } else _ = try sys.check(c.unlinkat(dir, filename, 0), "unlink(workspace)");
    const lock_name = try std.fmt.bufPrintSentinel(&buffer, "{s}.lock", .{name}, 0);
    if (c.unlinkat(dir, lock_name, 0) < 0 and c.__errno_location().* != c.ENOENT) return sys.failure("unlink(workspace lock)");
    _ = try sys.check(c.fsync(dir), "fsync(workspaces)");
}

fn sortedNames(allocator: Allocator, io: std.Io, dir: c_int) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    var iterator = (std.Io.Dir{ .handle = dir }).iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const name = entry.name[0 .. entry.name.len - 5];
        validateName(name) catch continue;
        try result.append(allocator, try allocator.dupe(u8, name));
    }
    std.mem.sort([]const u8, result.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return result.toOwnedSlice(allocator);
}

pub fn names(allocator: Allocator, io: std.Io) ![]const []const u8 {
    const dir = (try directory(allocator, io, false)) orelse return &.{};
    defer sys.close(dir);
    return sortedNames(allocator, io, dir);
}

// 卸载只清理可识别且未使用的存档。调用方持有目录锁直到删除计划执行完毕。
pub fn inactive(allocator: Allocator, io: std.Io) !?struct { dir: std.Io.Dir, layouts: []const []const u8 } {
    const dir = (try directory(allocator, io, false)) orelse return null;
    errdefer sys.close(dir);
    try lockDirectory(dir, true);
    var layouts: std.ArrayList([]const u8) = .empty;
    for (try sortedNames(allocator, io, dir)) |name| {
        requireIdle(dir, name) catch continue;
        const parsed = (readSnapshot(allocator, dir, name) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        }) orelse continue;
        parsed.deinit();
        try layouts.append(allocator, name);
    }
    return .{ .dir = .{ .handle = dir }, .layouts = layouts.items };
}

pub const Entry = struct {
    name: []const u8,
    panes: usize = 0,
    online: usize = 0,
    clients: usize = 0,
    updated: i64 = 0,
    snapshot: ?Snapshot = null,
};

// 名称、缩略图和有效会话名共享调用方的 arena。损坏的单个存档不应隐藏其他工作区。
pub fn list(allocator: Allocator, io: std.Io) ![]Entry {
    const dir = (try directory(allocator, io, false)) orelse return &.{};
    defer sys.close(dir);
    var entries: std.ArrayList(Entry) = .empty;
    for (try sortedNames(allocator, io, dir)) |name| {
        var row: Entry = .{ .name = name };
        row.clients = clientCount(dir, name) catch 0;
        const parsed = (readSnapshot(allocator, dir, name) catch |err| {
            if (err == error.OutOfMemory) return err;
            try entries.append(allocator, row);
            continue;
        }) orelse continue;
        row.snapshot = parsed.value;
        row.panes = parsed.value.panes.len;
        row.updated = parsed.value.updated;
        const panes = try allocator.dupe(Pane, parsed.value.panes);
        row.snapshot.?.panes = panes;
        for (panes) |*pane| {
            const id = pane.session_id orelse continue;
            const live = identity.resolveLive(allocator, id) catch |err| {
                if (err == error.OutOfMemory) return err;
                pane.session = "ended";
                continue;
            };
            row.online += 1;
            pane.session = live;
        }
        try entries.append(allocator, row);
    }
    return entries.toOwnedSlice(allocator);
}

pub fn printList(allocator: Allocator, io: std.Io, current: ?[]const u8) !void {
    const sessions = @import("sessions.zig");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const entries = try list(memory, io);
    if (entries.len == 0) return sys.writeAll(1, "No workspaces.\n", false);
    const table = c.isatty(1) != 0;
    const headings = [_][]const u8{ "NAME", "PANES", "ONLINE", "CLIENTS", "UPDATED" };
    var widths = [_]usize{ 4, 5, 6, 7, 7 };
    for (entries) |row| widths[0] = @max(widths[0], row.name.len);
    var output = std.Io.Writer.Allocating.init(memory);
    if (table) try output.writer.writeAll("  ");
    try sessions.writeRow(&output.writer, &headings, &widths, table);
    for (entries) |row| {
        const active = current != null and std.mem.eql(u8, current.?, row.name);
        if (table) try output.writer.writeAll(if (active) "* " else "  ");
        var date: [32]u8 = undefined;
        const fields = [_][]const u8{
            row.name,
            if (row.snapshot == null) "-" else try std.fmt.allocPrint(memory, "{d}", .{row.panes}),
            if (row.snapshot == null) "-" else try std.fmt.allocPrint(memory, "{d}", .{row.online}),
            try std.fmt.allocPrint(memory, "{d}", .{row.clients}),
            if (row.snapshot == null) "invalid" else try sys.formatDateTime(&date, @intCast(row.updated), sys.default_created_format),
        };
        try sessions.writeRow(&output.writer, &fields, &widths, table);
    }
    try sys.writeAll(1, output.written(), false);
}

fn testOpen(dir: std.Io.Dir) !*Store {
    const copy = try dir.openDir(std.testing.io, ".", .{ .iterate = true });
    return openIn(std.testing.allocator, std.testing.io, "dev", copy.handle, .create);
}

test "workspace edits are exclusive, transfer after flush and retain all viewers" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var geometry = try layout_engine.Layout.init(allocator, .{ .cols = 120, .rows = 42 }, .{ 3, 2 });
    defer geometry.deinit(allocator);
    try geometry.split(allocator, 0, .down);
    const panes = [_]Pane{
        .{ .number = 8, .session_id = "567812340000aaaabbbbccccddddeeee", .session = "frontend" },
        .{ .number = 0, .session_id = "123456780000aaaabbbbccccddddeeee", .session = "db", .read_only = true },
    };
    const store = try testOpen(tmp.dir);
    defer store.deinit();
    try std.testing.expect(!store.read_only);
    try std.testing.expect(try store.load(allocator) == null);
    for (0..100) |n| try store.save(&geometry, if (n % 2 == 1) 8 else 0, &panes);
    const viewer = try testOpen(tmp.dir);
    defer viewer.deinit();
    try std.testing.expect(viewer.read_only);
    try std.testing.expect(!try viewer.tryEdit());
    try std.testing.expectError(error.WorkspaceReadOnly, viewer.save(&geometry, 0, &panes));
    const address = (try viewer.editorAddress(allocator)).?;
    defer allocator.free(address);
    const expected = try std.fmt.allocPrint(allocator, "imx-reload-{d}", .{c.getpid()});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, address);
    try std.testing.expectError(error.WorkspaceBusy, requireIdle(tmp.dir.handle, "dev"));
    try std.testing.expectEqual(2, try clientCount(tmp.dir.handle, "dev"));
    try store.downgrade();
    try std.testing.expect(try viewer.tryEdit());
    const loaded = (try viewer.load(allocator)).?;
    defer loaded.deinit();
    try std.testing.expectEqual(8, loaded.value.focus);
    try std.testing.expectEqual(2, loaded.value.panes.len);
    try std.testing.expect(loaded.value.panes[1].read_only);
    try std.testing.expectEqualStrings(panes[1].session_id.?, loaded.value.panes[1].session_id.?);
    try viewer.save(&geometry, 0, &.{});
    try viewer.flush();
    try viewer.check();
    const empty = (try store.load(allocator)).?;
    defer empty.deinit();
    try std.testing.expectEqual(0, empty.value.panes.len);
}

test "workspace I/O failure wakes poller and next successful save clears the failure" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const store = try testOpen(tmp.dir);
    defer store.deinit();
    var geometry = try layout_engine.Layout.init(allocator, .{ .cols = 80, .rows = 20 }, .{ 0, 0 });
    defer geometry.deinit(allocator);
    try tmp.dir.createDir(io, "dev.json", .fromMode(0o700));
    try store.save(&geometry, 0, &.{});
    if (store.flush()) |_| return error.MissingWriteFailure else |_| {}
    var event = sys.pollFd(store.error_fd, true, false);
    try std.testing.expectEqual(1, c.poll(&event, 1, 0));
    if (store.check()) |_| return error.MissingWriteFailure else |_| {}
    try std.testing.expectEqual(0, c.poll(&event, 1, 0));
    try tmp.dir.deleteDir(io, "dev.json");
    try store.flush();
    try store.check();
    const saved = (try store.load(allocator)).?;
    defer saved.deinit();
    try std.testing.expectEqual(0, saved.value.panes.len);
}
