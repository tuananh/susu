const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const allocator = std.heap.page_allocator;

const c = @cImport({
    @cInclude("pwd.h");
    @cInclude("grp.h");
    @cInclude("sys/ioctl.h");
    @cInclude("termios.h");
    @cInclude("sys/un.h");
    @cInclude("unistd.h");
    @cInclude("sys/socket.h");
});

const FieldType = enum(u32) {
    Arg = 1,
    Env = 2,
    Exit = 3,
    Fd = 4,
    SessionType = 5,
    End = 6,
};

const SessionType = enum(u32) {
    Auto = 1,
    Interactive = 2,
    Noninteractive = 3,
};

const CapsudoMessage = extern struct {
    fieldtype: FieldType,
    length: usize,
    data: [0]u8,
};

const Session = struct {
    client_fd: posix.fd_t,
    stdin_fd: posix.fd_t = -1,
    stdout_fd: posix.fd_t = -1,
    stderr_fd: posix.fd_t = -1,
    session_type: SessionType = .Noninteractive,
    argv: std.ArrayListUnmanaged([]const u8),
    envp: std.ArrayListUnmanaged([]const u8),
};

fn writeAll(fd: posix.fd_t, buf: []const u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = try posix.write(fd, buf[off..]);
        off += n;
    }
}

fn sendExit(fd: posix.fd_t, code: c_int) !void {
    var header = CapsudoMessage{ .fieldtype = .Exit, .length = @sizeOf(c_int), .data = undefined };
    var tmp = try allocator.alloc(u8, @sizeOf(CapsudoMessage) + @sizeOf(c_int));
    defer allocator.free(tmp);
    std.mem.copyForwards(u8, tmp[0..@sizeOf(CapsudoMessage)], std.mem.asBytes(&header));
    std.mem.copyForwards(u8, tmp[@sizeOf(CapsudoMessage)..], std.mem.asBytes(&code));
    try writeAll(fd, tmp);
}

fn parseMode(spec: []const u8) ?posix.mode_t {
    return std.fmt.parseUnsigned(posix.mode_t, spec, 8) catch null;
}

const OwnerSpec = struct { uid: posix.uid_t, gid: posix.gid_t };

fn parseOwner(spec: []const u8) ?OwnerSpec {
    var it = std.mem.splitSequence(u8, spec, ":");
    const user = it.next() orelse return null;
    const group = it.next();

    var uid: posix.uid_t = @as(posix.uid_t, @bitCast(@as(c_int, -1)));
    var gid: posix.gid_t = @as(posix.gid_t, @bitCast(@as(c_int, -1)));

    if (user.len != 0) {
        if (std.fmt.parseUnsigned(u32, user, 10)) |val| {
            uid = @intCast(val);
        } else |_| {
            const user_buf = allocator.alloc(u8, user.len + 1) catch return null;
            defer allocator.free(user_buf);
            std.mem.copyForwards(u8, user_buf[0..user.len], user);
            user_buf[user.len] = 0;
            const pw = c.getpwnam(@as([*:0]const u8, @ptrCast(user_buf.ptr))) orelse return null;
            uid = @intCast(pw.*.pw_uid);
            gid = @intCast(pw.*.pw_gid);
        }
    }

    if (group) |g| {
        if (std.fmt.parseUnsigned(u32, g, 10)) |val| {
            gid = @intCast(val);
        } else |_| {
            const grp_buf = allocator.alloc(u8, g.len + 1) catch return null;
            defer allocator.free(grp_buf);
            std.mem.copyForwards(u8, grp_buf[0..g.len], g);
            grp_buf[g.len] = 0;
            const gr = c.getgrnam(@as([*:0]const u8, @ptrCast(grp_buf.ptr))) orelse return null;
            gid = @intCast(gr.*.gr_gid);
        }
    }

    if (uid == @as(posix.uid_t, @bitCast(@as(c_int, -1))) and gid == @as(posix.gid_t, @bitCast(@as(c_int, -1)))) return null;
    return .{ .uid = uid, .gid = gid };
}

fn openListener(path: []const u8, owner: ?OwnerSpec, mode: posix.mode_t) !posix.fd_t {
    var addr = c.sockaddr_un{ .sun_family = posix.AF.UNIX, .sun_path = [_]u8{0} ** 108 };
    if (path.len >= addr.sun_path.len) return error.SocketPathTooLong;
    std.mem.copyForwards(u8, addr.sun_path[0..path.len], path);
    addr.sun_path[path.len] = 0;
    _ = posix.unlink(path) catch {};
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    const socklen: posix.socklen_t = @intCast(@sizeOf(c.sockaddr_un));
    try posix.bind(fd, @ptrCast(&addr), socklen);
    if (owner) |og| {
        const zpath = try allocator.alloc(u8, path.len + 1);
        defer allocator.free(zpath);
        std.mem.copyForwards(u8, zpath[0..path.len], path);
        zpath[path.len] = 0;
        if (c.chown(@as([*:0]const u8, @ptrCast(zpath.ptr)), og.uid, og.gid) != 0)
            return error.ChownFailed;
    }
    try posix.fchmodat(posix.AT.FDCWD, path, mode, 0);
    try posix.listen(fd, 50);
    return fd;
}

fn receiveConfiguration(sess: *Session) !void {
    while (true) {
        var header: CapsudoMessage = undefined;
        var control: [c.CMSG_SPACE(@sizeOf(posix.fd_t) * 3)]u8 = undefined;
        var iov = [_]posix.iovec{
            .{ .base = @ptrCast(&header), .len = @sizeOf(CapsudoMessage) },
        };

        var msgh = linux.msghdr{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = iov.len,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };

        const rc = linux.recvmsg(@intCast(sess.client_fd), &msgh, 0);
        const e = linux.E.init(rc);
        if (e != .SUCCESS) return error.ProtocolError;
        const n: usize = rc;
        if (n != @sizeOf(CapsudoMessage)) return error.ProtocolError;

        var payload = try allocator.alloc(u8, header.length);
        defer allocator.free(payload);
        if (header.length > 0) {
            const m = try posix.read(sess.client_fd, payload);
            if (m != header.length) return error.ProtocolError;
        }

        switch (header.fieldtype) {
            .Arg => {
                if (payload.len == 0) return error.ProtocolError;
                const s = payload[0 .. payload.len - 1]; // drop trailing NUL
                const dup = try allocator.alloc(u8, s.len);
                std.mem.copyForwards(u8, dup, s);
                try sess.argv.append(allocator, dup);
            },
            .Env => {
                if (payload.len == 0) return error.ProtocolError;
                const s = payload[0 .. payload.len - 1]; // drop trailing NUL
                const dup = try allocator.alloc(u8, s.len);
                std.mem.copyForwards(u8, dup, s);
                try sess.envp.append(allocator, dup);
            },
            .Fd => {
                const data_start = @sizeOf(c.cmsghdr);
                const data_bytes = control[data_start .. data_start + @sizeOf(posix.fd_t) * 3];
                const fds = std.mem.bytesAsSlice(posix.fd_t, data_bytes);
                sess.stdin_fd = fds[0];
                sess.stdout_fd = fds[1];
                sess.stderr_fd = fds[2];
            },
            .SessionType => {
                const st = std.mem.bytesAsValue(SessionType, payload[0..@sizeOf(SessionType)]);
                sess.session_type = st.*;
            },
            .End => return,
            else => {},
        }
    }
}

fn makeCStringListZ(alloc: std.mem.Allocator, items: [][]const u8) ![*:null]const ?[*:0]const u8 {
    const list = try alloc.alloc(?[*:0]const u8, items.len + 1);
    for (items, 0..) |item, idx| {
        const buf = try alloc.alloc(u8, item.len + 1);
        std.mem.copyForwards(u8, buf[0..item.len], item);
        buf[item.len] = 0;
        list[idx] = @as([*:0]const u8, @ptrCast(buf.ptr));
    }
    list[items.len] = null;
    return @ptrCast(list.ptr);
}

fn childLoop(base_env: [][]const u8, base_args: [][]const u8, client_fd: posix.fd_t) !noreturn {
    var session = Session{
        .client_fd = client_fd,
        .argv = .{},
        .envp = .{},
    };
    defer session.argv.deinit(allocator);
    defer session.envp.deinit(allocator);

    for (base_args) |a| try session.argv.append(allocator, a);
    for (base_env) |e| try session.envp.append(allocator, e);

    try receiveConfiguration(&session);

    if (session.argv.items.len == 0) try session.argv.append(allocator, "sh");

    const child = try posix.fork();
    if (child == 0) {
        _ = posix.setsid() catch {};
        posix.dup2(session.stdin_fd, posix.STDIN_FILENO) catch posix.exit(127);
        posix.dup2(session.stdout_fd, posix.STDOUT_FILENO) catch posix.exit(127);
        posix.dup2(session.stderr_fd, posix.STDERR_FILENO) catch posix.exit(127);

        if (session.session_type == .Interactive) {
            _ = c.ioctl(posix.STDIN_FILENO, c.TIOCSCTTY, @as(c_int, 0));
        }

        const argv_z = try makeCStringListZ(allocator, session.argv.items);
        const envp_z = try makeCStringListZ(allocator, session.envp.items);
        posix.execvpeZ(argv_z[0].?, argv_z, envp_z) catch posix.exit(127);
    }

    const status: u32 = posix.waitpid(child, 0).status;

    var exit_code: c_int = 1;
    // Portable-ish decoding of wait status (matches the usual POSIX macros).
    const sig: u32 = status & 0x7f;
    if (sig == 0) {
        exit_code = @intCast((status >> 8) & 0xff);
    } else if (sig != 0x7f) {
        exit_code = @intCast(128 + sig);
    }
    try sendExit(session.client_fd, exit_code);
    posix.exit(0);
}

fn daemonLoop(sock_path: []const u8, base_env: [][]const u8, base_args: [][]const u8, owner: ?OwnerSpec, mode: posix.mode_t) !noreturn {
    const fd = try openListener(sock_path, owner, mode);
    while (true) {
        const client = try posix.accept(fd, null, null, 0);
        const pid = try posix.fork();
        switch (pid) {
            0 => {
                _ = posix.close(fd);
                try childLoop(base_env, base_args, client);
            },
            else => {},
        }
    }
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var args_iter = try std.process.argsWithAllocator(alloc);
    defer args_iter.deinit();
    _ = args_iter.next(); // skip argv0

    var socket_path: ?[]const u8 = null;
    var base_env = std.ArrayListUnmanaged([]const u8){};
    defer base_env.deinit(alloc);
    var base_args = std.ArrayListUnmanaged([]const u8){};
    defer base_args.deinit(alloc);
    var owner: ?OwnerSpec = null;
    var mode: posix.mode_t = 0o770;

    while (args_iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "-s")) {
            socket_path = args_iter.next() orelse return error.NoSocket;
        } else if (std.mem.eql(u8, arg, "-e")) {
            const v = args_iter.next() orelse return error.NoEnv;
            try base_env.append(alloc, v);
        } else if (std.mem.eql(u8, arg, "-o")) {
            const v = args_iter.next() orelse return error.NoOwner;
            owner = parseOwner(v) orelse return error.BadOwner;
        } else if (std.mem.eql(u8, arg, "-m")) {
            const v = args_iter.next() orelse return error.NoMode;
            mode = parseMode(v) orelse return error.BadMode;
        } else {
            try base_args.append(alloc, arg);
            break;
        }
    }
    while (args_iter.next()) |rest| try base_args.append(alloc, rest);

    const sock = socket_path orelse return error.NoSocket;
    try daemonLoop(sock, base_env.items, base_args.items, owner, mode);
}
