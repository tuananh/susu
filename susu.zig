const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const allocator = std.heap.page_allocator;

const c = @cImport({
    @cInclude("pty.h");
    @cInclude("termios.h");
    @cInclude("sys/ioctl.h");
    @cInclude("sys/un.h");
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

fn writeAll(fd: posix.fd_t, buf: []const u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = try posix.write(fd, buf[off..]);
        off += n;
    }
}

fn sendMessage(fd: posix.fd_t, field: FieldType, payload: []const u8) !void {
    var header = CapsudoMessage{
        .fieldtype = field,
        .length = payload.len,
        .data = undefined,
    };

    var tmp = try allocator.alloc(u8, @sizeOf(CapsudoMessage) + payload.len);
    defer allocator.free(tmp);

    std.mem.copyForwards(u8, tmp[0..@sizeOf(CapsudoMessage)], std.mem.asBytes(&header));
    std.mem.copyForwards(u8, tmp[@sizeOf(CapsudoMessage)..], payload);

    try writeAll(fd, tmp);
}

fn sendSessionType(fd: posix.fd_t, session: SessionType) !void {
    var value = session;
    try sendMessage(fd, .SessionType, std.mem.asBytes(&value));
}

fn sendFds(fd: posix.fd_t, fd_table: [3]posix.fd_t) !void {
    var msg = CapsudoMessage{ .fieldtype = .Fd, .length = 0, .data = undefined };
    var iov = [_]posix.iovec_const{
        .{ .base = @as([*]const u8, @ptrCast(&msg)), .len = @sizeOf(CapsudoMessage) },
    };

    var control: [c.CMSG_SPACE(@sizeOf(posix.fd_t) * 3)]u8 align(@alignOf(c.cmsghdr)) = undefined;
    const cmsg_len = c.CMSG_LEN(@sizeOf(posix.fd_t) * 3);
    {
        const hdr_ptr: *c.cmsghdr = @ptrCast(@alignCast(&control));
        hdr_ptr.* = c.cmsghdr{
            .cmsg_len = cmsg_len,
            .cmsg_level = c.SOL_SOCKET,
            .cmsg_type = c.SCM_RIGHTS,
        };

        const data_start = @sizeOf(c.cmsghdr);
        const data_bytes = control[data_start .. data_start + @sizeOf(posix.fd_t) * 3];
        const out = std.mem.bytesAsSlice(posix.fd_t, data_bytes);
        out[0] = fd_table[0];
        out[1] = fd_table[1];
        out[2] = fd_table[2];
    }

    var hdr = posix.msghdr_const{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = iov.len,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };

    _ = try posix.sendmsg(fd, &hdr, 0);
}

fn connectSocket(path: []const u8) !posix.fd_t {
    var addr = c.sockaddr_un{ .sun_family = posix.AF.UNIX, .sun_path = [_]u8{0} ** 108 };
    if (path.len >= addr.sun_path.len) return error.SocketPathTooLong;
    std.mem.copyForwards(u8, addr.sun_path[0..path.len], path);
    addr.sun_path[path.len] = 0;
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    const socklen: posix.socklen_t = @intCast(@sizeOf(c.sockaddr_un));
    try posix.connect(fd, @ptrCast(&addr), socklen);
    return fd;
}

fn determineSession() SessionType {
    const is_tty = posix.isatty(posix.STDIN_FILENO) and posix.isatty(posix.STDOUT_FILENO);
    return if (is_tty) .Interactive else .Noninteractive;
}

fn setupPty() !struct { ours: posix.fd_t, theirs: posix.fd_t, saved: c.termios } {
    var win: c.winsize = undefined;
    if (c.ioctl(posix.STDIN_FILENO, c.TIOCGWINSZ, &win) != 0) return error.IoctlFailed;

    var tio: c.termios = undefined;
    if (c.tcgetattr(posix.STDIN_FILENO, &tio) != 0) return error.TermAttrFailed;

    var master: c_int = undefined;
    var slave: c_int = undefined;
    if (c.openpty(&master, &slave, null, &tio, &win) != 0) return error.OpenPtyFailed;

    return .{ .ours = @intCast(master), .theirs = @intCast(slave), .saved = tio };
}

fn relay(from_fd: posix.fd_t, to_fd: posix.fd_t) !void {
    var buf: [8192]u8 = undefined;
    const n = try posix.read(from_fd, &buf);
    if (n > 0) {
        try writeAll(to_fd, buf[0..n]);
    }
}

fn recvExit(fd: posix.fd_t) noreturn {
    var hdr: CapsudoMessage = undefined;
    const n = posix.read(fd, std.mem.asBytes(&hdr)) catch unreachable;
    if (n != @sizeOf(CapsudoMessage)) posix.exit(1);

    var payload = std.heap.page_allocator.alloc(u8, hdr.length) catch posix.exit(1);
    defer allocator.free(payload);

    const m = posix.read(fd, payload) catch posix.exit(1);
    if (m != hdr.length) posix.exit(1);

    if (hdr.fieldtype == .Exit and payload.len >= @sizeOf(c_int)) {
        const code = std.mem.bytesAsValue(c_int, payload[0..@sizeOf(c_int)]);
        posix.exit(@intCast(code.*));
    }

    posix.exit(1);
}

fn setupConnection(sock: []const u8, session: SessionType, envs: [][]const u8, args: [][]const u8, fd_table: [3]posix.fd_t) !posix.fd_t {
    const fd = try connectSocket(sock);

    for (envs) |e| {
        const tmp = try std.mem.concat(allocator, u8, &.{ e, "\x00" });
        defer allocator.free(tmp);
        try sendMessage(fd, .Env, tmp);
    }

    for (args) |a| {
        const tmp = try std.mem.concat(allocator, u8, &.{ a, "\x00" });
        defer allocator.free(tmp);
        try sendMessage(fd, .Arg, tmp);
    }

    try sendSessionType(fd, session);
    try sendFds(fd, fd_table);
    try sendMessage(fd, .End, "");

    return fd;
}

fn clientInteractive(sock: []const u8, envs: [][]const u8, args: [][]const u8) !noreturn {
    const pty = try setupPty();

    var raw = pty.saved;
    c.cfmakeraw(&raw);
    _ = c.tcsetattr(posix.STDIN_FILENO, c.TCSANOW, &raw);

    const fd = try setupConnection(sock, .Interactive, envs, args, .{ pty.theirs, pty.theirs, pty.theirs });

    var fds = [_]linux.pollfd{
        .{ .fd = posix.STDIN_FILENO, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = pty.ours, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
    };

    while (true) {
        const rc = linux.poll(&fds, fds.len, -1);
        if (rc < 0) posix.exit(1);

        if (fds[0].revents & linux.POLL.IN != 0) relay(posix.STDIN_FILENO, pty.ours) catch posix.exit(1);
        if (fds[1].revents & linux.POLL.IN != 0) relay(pty.ours, posix.STDOUT_FILENO) catch posix.exit(1);
        if (fds[2].revents & linux.POLL.IN != 0) recvExit(fd);
    }
}

fn clientNoninteractive(sock: []const u8, envs: [][]const u8, args: [][]const u8) !noreturn {
    const fd = try setupConnection(sock, .Noninteractive, envs, args, .{ posix.STDIN_FILENO, posix.STDOUT_FILENO, posix.STDERR_FILENO });

    var fds = [_]linux.pollfd{
        .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
    };

    while (true) {
        const rc = linux.poll(&fds, fds.len, -1);
        if (rc < 0) posix.exit(1);
        if (fds[0].revents & linux.POLL.IN != 0) recvExit(fd);
    }
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var args_iter = try std.process.argsWithAllocator(alloc);
    defer args_iter.deinit();

    // skip argv[0]
    _ = args_iter.next();

    var socket_path: ?[]const u8 = null;
    var envs = std.ArrayListUnmanaged([]const u8){};
    defer envs.deinit(alloc);
    var passed_args = std.ArrayListUnmanaged([]const u8){};
    defer passed_args.deinit(alloc);
    var session: SessionType = .Auto;

    while (args_iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "-s")) {
            if (args_iter.next()) |v| socket_path = v else return error.MissingSocket;
        } else if (std.mem.eql(u8, arg, "-e")) {
            if (args_iter.next()) |v| try envs.append(alloc, v) else return error.MissingEnv;
        } else if (std.mem.eql(u8, arg, "-i")) {
            session = .Interactive;
        } else if (std.mem.eql(u8, arg, "-n")) {
            session = .Noninteractive;
        } else {
            try passed_args.append(alloc, arg);
            break;
        }
    }

    while (args_iter.next()) |rest| {
        try passed_args.append(alloc, rest);
    }

    const sock = socket_path orelse return error.NoSocketGiven;
    if (session == .Auto) session = determineSession();

    switch (session) {
        .Interactive => try clientInteractive(sock, envs.items, passed_args.items),
        .Noninteractive => try clientNoninteractive(sock, envs.items, passed_args.items),
        else => unreachable,
    }
}
