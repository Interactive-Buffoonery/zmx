//! libzmx - programmatic client interface for zmx IPC.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const build_options = @import("build_options");

pub const has_daemon = if (@hasDecl(build_options, "has_daemon")) build_options.has_daemon else true;

const ipc = @import("ipc.zig");
const socket = @import("socket.zig");
const Cfg = @import("cfg.zig");
const util = @import("util.zig");
const label = @import("label.zig");
const lib_posix = @import("posix.zig");
const cross = @import("cross");
const signal = @import("signal.zig");
const loop = @import("loop.zig");
const status = @import("status.zig");
const Daemon = if (has_daemon) loop.Daemon else struct {};

pub const HistoryFormat = util.HistoryFormat;
pub const SessionEntry = util.SessionEntry;

pub const CreateOptions = struct {
    command: ?[]const []const u8 = null,
    cwd: ?[]const u8 = null,
    shell: ?[]const u8 = null,
    labels: ?[]const u8 = null,
    is_task_mode: bool = false,
    quiet: bool = false,
    managed_watch_key_file: ?[]const u8 = null,
};

pub const AttachOptions = struct {
    existing_only: bool = false,
    status_config: status.StatusConfig = .{ .path = null, .token = null },
    command: ?[]const []const u8 = null,
    cwd: ?[]const u8 = null,
    shell: ?[]const u8 = null,
    labels: ?[]const u8 = null,
    tracked_env: ?[]const u8 = null,
    managed_watch_key_file: ?[]const u8 = null,
};

pub const RunOptions = struct {
    detached: bool = false,
    vt: bool = false,
    cwd: ?[]const u8 = null,
    shell: ?[]const u8 = null,
    stdin_bytes: ?[]const u8 = null,
    output_writer: ?*Io.Writer = null,
};

pub const KillOptions = struct {
    force: bool = false,
};

/// Ensure a session daemon is running in the background without attaching.
/// Resolves socket_dir and session prefix automatically.
/// If the session does not exist yet, forks the daemon internally (and exits
/// the daemon child process when the session ends so it never returns to caller).
/// Returns true if a new session was created, false if it already existed.
pub fn create(alloc: Allocator, io: Io, name: []const u8, opts: CreateOptions) !bool {
    if (!has_daemon) @compileError("create() requires -Ddaemon=true");
    signal.ignoreSigpipe();
    const sesh = try socket.getSeshName(alloc, name);
    defer alloc.free(sesh);

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    var daemon = Daemon.init(io, &cfg, sesh, socket_path);
    daemon.command = opts.command;
    if (opts.cwd) |cwd| daemon.setCwd(cwd);
    if (opts.shell) |sh| daemon.shell = sh;
    daemon.is_task_mode = opts.is_task_mode;
    daemon.quiet = opts.quiet;

    const is_daemon_proc = daemon.ensureSession(io, opts.managed_watch_key_file) catch |err| switch (err) {
        error.AddressInUse => return false,
        else => return err,
    };
    if (is_daemon_proc) {
        std.process.exit(0);
    }
    if (!daemon.created_session) return false;

    if (opts.labels) |kvs| {
        try setResolved(alloc, io, sesh, kvs);
    }

    return daemon.created_session;
}

/// Connect to an existing session's Unix domain socket and return the socket fd.
pub fn connect(alloc: Allocator, io: Io, name: []const u8) !i32 {
    const sesh = try socket.getSeshName(alloc, name);
    defer alloc.free(sesh);

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    return socket.sessionConnect(socket_path);
}

/// Attach the current process's stdin/stdout TTY to a session (creating if needed).
pub fn attach(alloc: Allocator, io: Io, name: []const u8, opts: AttachOptions) !void {
    signal.ignoreSigpipe();
    if (opts.existing_only and (opts.labels != null or opts.managed_watch_key_file != null)) return error.InvalidFlagCombination;
    if (comptime !has_daemon) {
        if (opts.managed_watch_key_file != null) return error.InvalidFlagCombination;
        return attachClientOnly(alloc, io, name, opts);
    }
    const sesh = try socket.getSeshName(alloc, name);
    defer alloc.free(sesh);
    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);
    const path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(path);
    var daemon = Daemon.init(io, &cfg, sesh, path);
    daemon.command = opts.command;
    if (opts.cwd) |cwd| daemon.setCwd(cwd);
    if (opts.shell) |sh| daemon.shell = sh;
    return attachDaemon(alloc, io, &daemon, opts);
}
fn attachClientOnly(alloc: Allocator, io: Io, name: []const u8, opts: AttachOptions) !void {
    signal.ignoreSigpipe();
    const cur_sesh = socket.getSeshNameFromEnv();
    if (cur_sesh.len > 0) {
        const target_sesh = try socket.getSeshName(alloc, name);
        defer alloc.free(target_sesh);
        return sendStandalone(alloc, io, cur_sesh, .Switch, target_sesh);
    }

    const sesh = try socket.getSeshName(alloc, name);
    defer alloc.free(sesh);

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    if (opts.labels) |kvs| {
        try setResolved(alloc, io, sesh, kvs);
    }

    var probe = try verifyExistingSession(alloc, io, cfg.socket_dir, sesh, socket_path);
    defer probe.deinit();
    const client_sock = probe.takeFd();

    var orig_termios: cross.termios = undefined;
    const stdin_is_tty = cross.tcgetattr(lib_posix.STDIN_FILENO, &orig_termios) == 0;
    const restore_seq = "\x1bc\x1b]110\x1b\\\x1b]111\x1b\\\x1b]112\x1b\\";

    defer {
        if (stdin_is_tty) {
            _ = cross.tcsetattr(lib_posix.STDIN_FILENO, cross.TCSAFLUSH, &orig_termios);
        }
        restoreTerminalOutput(restore_seq);
    }

    if (stdin_is_tty) {
        var raw_termios = orig_termios;
        cross.cfmakeraw(&raw_termios);
        raw_termios.c_cc[cross.VLNEXT] = cross._POSIX_VDISABLE;
        raw_termios.c_cc[cross.VQUIT] = cross._POSIX_VDISABLE;
        raw_termios.c_cc[cross.VMIN] = 1;
        raw_termios.c_cc[cross.VTIME] = 0;
        _ = cross.tcsetattr(lib_posix.STDIN_FILENO, cross.TCSANOW, &raw_termios);
    }

    const clear_seq = "\x1b[0m\x1b[2J\x1b[H";
    _ = try lib_posix.write(lib_posix.STDOUT_FILENO, clear_seq);

    const env_str = opts.tracked_env orelse "";
    const looper = try loop.clientLoop(client_sock, env_str, opts.status_config, sesh, io);
    if (looper.lost_connection) reportDisconnect(alloc, io, opts.status_config, sesh, socket_path, probe);
    switch (looper.kind) {
        .detach => return,
        .switch_session => {
            if (looper.session_name) |target_name| {
                // When `zmx attach <target>` moves this terminal to another
                // session, leave raw mode so Ctrl C sends SIGINT instead of
                // ordinary input. The user can then stop this client if
                // connecting to the target session stalls.
                if (stdin_is_tty) {
                    _ = cross.tcsetattr(lib_posix.STDIN_FILENO, cross.TCSAFLUSH, &orig_termios);
                }
                restoreTerminalOutput(restore_seq);
                var new_opts = opts;
                new_opts.labels = null;
                return attachClientOnly(alloc, io, target_name, new_opts);
            }
        },
    }
}

// The event loop has restored the original file flags. A final reset
// must not block forever on the same full pipe that caused an eviction.
fn restoreTerminalOutput(sequence: []const u8) void {
    const fd = lib_posix.STDOUT_FILENO;
    const flags = lib_posix.fcntl(fd, lib_posix.F.GETFL, 0) catch return;
    _ = lib_posix.fcntl(fd, lib_posix.F.SETFL, flags | lib_posix.O_NONBLOCK) catch return;
    defer _ = lib_posix.fcntl(fd, lib_posix.F.SETFL, flags) catch {};
    _ = lib_posix.write(fd, sequence) catch {};
}

// A slow reader may lose only its attachment. Reconnect without charging
// the crash budget only when the original daemon still answers.
fn reportDisconnect(alloc: std.mem.Allocator, io: std.Io, cfg: status.StatusConfig, name: []const u8, path: []const u8, original: ?ipc.SessionProbeResult) void {
    if (cfg.path == null or cfg.token == null) return;
    var reason: ipc.SessionEndReason = .unknown;
    if (original) |before| {
        if (ipc.probeSession(alloc, path)) |after| {
            defer after.deinit();
            if (before.info.daemon_pid > 0 and before.info.daemon_pid == after.info.daemon_pid and before.info.created_at == after.info.created_at) {
                reason = .detached;
            }
        } else |_| {}
    }
    status.StatusFile.emitSessionEnd(alloc, cfg, reason.statusString(), 0, name, @intCast(std.Io.Timestamp.now(io, .real).toSeconds())) catch |err| {
        std.log.warn("failed to report disconnect: {s}", .{@errorName(err)});
    };
}

fn attachDaemon(
    gpa: std.mem.Allocator,
    io: std.Io,
    daemon: *Daemon,
    opts: AttachOptions,
) !void {
    var identity: ?ipc.SessionProbeResult = null;
    defer if (identity) |probe| probe.deinit();
    if (opts.existing_only) {
        identity = try verifyExistingSession(
            gpa,
            io,
            daemon.cfg.socket_dir,
            daemon.session_name,
            daemon.socket_path,
        );
    }

    const sesh = socket.getSeshNameFromEnv();
    if (sesh.len > 0) {
        if (opts.managed_watch_key_file != null) return error.NestedManagedAttach;
        return sendStandalone(gpa, io, sesh, .Switch, daemon.session_name);
    }

    if (!opts.existing_only) {
        const is_daemon_proc = try daemon.ensureSession(io, opts.managed_watch_key_file);
        if (is_daemon_proc) std.process.exit(0);
    }

    // The session exists now, so labels land before the client takes over the
    // terminal. Doing it here rather than in a follow-up `zmx set` keeps a
    // supervisor from leaving an unlabelled session behind if it dies in
    // between the two calls.
    if (opts.labels) |kvs| {
        try setResolved(gpa, io, daemon.session_name, kvs);
    }

    const client_sock = if (opts.existing_only)
        identity.?.takeFd()
    else
        try socket.sessionConnect(daemon.socket_path);
    if (!opts.existing_only and opts.status_config.path != null and opts.status_config.token != null) {
        identity = ipc.probeSession(gpa, daemon.socket_path) catch null;
        if (identity) |*probe| lib_posix.close(probe.takeFd());
    }
    status.StatusFile.emitAttached(
        gpa,
        opts.status_config,
        daemon.created_session,
        if (identity) |probe| probe.info.daemon_pid else 0,
        if (identity) |probe| probe.info.created_at else 0,
        daemon.session_name,
        @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
    ) catch |err| std.log.warn("failed to emit attached status: {s}", .{@errorName(err)});
    std.log.info("attached session={s}", .{daemon.session_name});
    //  This is typically used with tcsetattr() to modify terminal settings.
    //      - you first get the current settings with tcgetattr()
    //      - modify the desired attributes in the termios structure
    //      - then apply the changes with tcsetattr().
    //  This prevents unintended side effects by preserving other settings.
    // restore stdin fd to its original state after exiting.
    // Use TCSAFLUSH to discard any unread input, preventing stale input after detach.
    //
    // tcgetattr fails when stdin is not a TTY (e.g. piped). In that case,
    // skip terminal setup entirely rather than applying undefined stack bytes
    // via tcsetattr.
    var orig_termios: cross.termios = undefined;
    const stdin_is_tty = cross.tcgetattr(lib_posix.STDIN_FILENO, &orig_termios) == 0;

    // RIS, OSC 10/11/12
    const restore_seq = "\x1bc\x1b]110\x1b\\\x1b]111\x1b\\\x1b]112\x1b\\";

    defer {
        if (stdin_is_tty) {
            _ = cross.tcsetattr(lib_posix.STDIN_FILENO, cross.TCSAFLUSH, &orig_termios);
        }
        // Reset terminal modes on detach
        restoreTerminalOutput(restore_seq);
    }

    if (stdin_is_tty) {
        var raw_termios = orig_termios;
        //  set raw mode after successful connection.
        //      disables canonical mode (line buffering), input echoing, signal generation from
        //      control characters (like Ctrl+C), and flow control.
        cross.cfmakeraw(&raw_termios);

        // Additional granular raw mode settings for precise control
        // (matches what abduco and shpool do)
        raw_termios.c_cc[cross.VLNEXT] = cross._POSIX_VDISABLE; // Disable literal-next (Ctrl-V)
        // We want to intercept Ctrl+\ (SIGQUIT) so we can use it as a detach key
        raw_termios.c_cc[cross.VQUIT] = cross._POSIX_VDISABLE; // Disable SIGQUIT (Ctrl+\)
        raw_termios.c_cc[cross.VMIN] = 1; // Minimum chars to read: return after 1 byte
        raw_termios.c_cc[cross.VTIME] = 0; // Read timeout: no timeout, return immediately

        _ = cross.tcsetattr(lib_posix.STDIN_FILENO, cross.TCSANOW, &raw_termios);
    }

    // Clear screen before attaching. This provides a clean slate before
    // the session restore.
    const clear_seq = "\x1b[2J\x1b[H";
    _ = try lib_posix.write(lib_posix.STDOUT_FILENO, clear_seq);

    const looper = try loop.clientLoop(client_sock, opts.tracked_env orelse "", opts.status_config, daemon.session_name, io);
    if (looper.lost_connection) reportDisconnect(gpa, io, opts.status_config, daemon.session_name, daemon.socket_path, identity);
    switch (looper.kind) {
        .detach => return,
        .switch_session => {
            if (looper.session_name) |session_name| {
                // Leave raw mode so Ctrl C can stop this client if connecting
                // to the target session stalls.
                if (stdin_is_tty) {
                    _ = cross.tcsetattr(lib_posix.STDIN_FILENO, cross.TCSAFLUSH, &orig_termios);
                }
                // Reset terminal modes when switching sessions
                restoreTerminalOutput(restore_seq);

                const target_path = socket.getSocketPath(
                    gpa,
                    daemon.cfg.socket_dir,
                    session_name,
                ) catch |err| switch (err) {
                    error.NameTooLong => return socket.printSessionNameTooLong(
                        io,
                        session_name,
                        daemon.cfg.socket_dir,
                    ),
                    error.OutOfMemory => return err,
                };
                defer gpa.free(target_path);

                var target_daemon = Daemon.init(io, daemon.cfg, session_name, target_path);
                // Use the cwd from the previous daemon if available (sent by the daemon),
                // otherwise fall back to the client's original cwd
                const switch_cwd = looper.cwd orelse daemon.cwd;
                std.log.info("switching to new session cwd={s}", .{switch_cwd});
                target_daemon.setCwd(switch_cwd);
                target_daemon.shell = daemon.shell;
                return attachDaemon(gpa, io, &target_daemon, .{
                    .tracked_env = opts.tracked_env,
                    .status_config = opts.status_config,
                });
            }
        },
    }
}

fn verifyExistingSession(
    alloc: std.mem.Allocator,
    io: std.Io,
    socket_dir: []const u8,
    session_name: []const u8,
    socket_path: []const u8,
) !ipc.SessionProbeResult {
    var dir = std.Io.Dir.openDirAbsolute(io, socket_dir, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.SessionNotFound,
        else => return err,
    };
    defer dir.close(io);
    const exists = socket.sessionExists(io, dir, session_name) catch |err| switch (err) {
        error.FileNotUnixSocket => return error.SessionNotFound,
        else => return err,
    };
    if (!exists) return error.SessionNotFound;

    return ipc.probeSession(alloc, socket_path) catch return error.SessionUnresponsive;
}

/// Detach all clients from the specified session (or current ZMX_SESSION if "." or empty).
pub fn detach(alloc: Allocator, io: Io, name: []const u8) !void {
    const sesh = try socket.resolveSessionOrEnv(alloc, io, if (name.len == 0) null else name);
    defer alloc.free(sesh);
    return detachResolved(alloc, io, sesh);
}

/// Internal entry point for a literal session name already resolved by the caller.
pub fn detachResolved(alloc: Allocator, io: Io, sesh: []const u8) !void {
    return sendStandalone(alloc, io, sesh, .DetachAll, "");
}

/// List all active sessions. Caller owns the returned slice and entries.
pub fn list(alloc: Allocator, io: Io) ![]SessionEntry {
    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    var sessions = try util.get_session_entries(alloc, io, cfg.socket_dir);
    return sessions.toOwnedSlice(alloc);
}

pub const KillStatus = enum {
    killed,
    cleaned_stale,
};

/// Kill a session and wait for its socket to close.
pub fn kill(alloc: Allocator, io: Io, name: []const u8, opts: KillOptions) !KillStatus {
    const sesh = try socket.getSeshName(alloc, name);
    defer alloc.free(sesh);
    return killResolved(alloc, io, sesh, opts);
}

/// Internal entry point for a literal session name already resolved by the caller.
pub fn killResolved(alloc: Allocator, io: Io, sesh: []const u8, opts: KillOptions) !KillStatus {
    signal.ignoreSigpipe();

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    var dir = try std.Io.Dir.openDirAbsolute(io, cfg.socket_dir, .{});
    defer dir.close(io);

    const exists = try socket.sessionExists(io, dir, sesh);
    if (!exists) return error.SessionNotFound;

    const fd = ipc.connectSession(socket_path) catch |err| {
        if (opts.force or err == error.ConnectionRefused) {
            socket.cleanupStaleSocket(io, dir, sesh);
            return .cleaned_stale;
        }
        return error.SessionUnresponsive;
    };
    defer lib_posix.close(fd);

    ipc.send(fd, .Kill, "") catch |err| switch (err) {
        error.BrokenPipe, error.ConnectionResetByPeer => return .killed,
        else => return err,
    };

    var drain: [256]u8 = undefined;
    while (true) {
        const n = lib_posix.read(fd, &drain) catch break;
        if (n == 0) break;
    }
    return .killed;
}

pub const KillExpectation = struct {
    pid: i32,
    created_at: u64,
    daemon_pid: ?i32 = null,
    no_clients: bool = false,

    fn matches(self: KillExpectation, info: ipc.Info) bool {
        if (info.pid != self.pid or info.created_at != self.created_at) return false;
        if (self.daemon_pid) |daemon_pid| if (info.daemon_pid != daemon_pid) return false;
        return !self.no_clients or info.clients_len == 0;
    }
};

/// Kill only the daemon the caller approved. Info and Kill share one
/// connection, so the Kill cannot reach a daemon that replaced the approved
/// one under the same name. Never deletes a socket: one that cannot be
/// verified may belong to a live replacement.
/// `no_clients` is checked against the Info reply only: the daemon does not
/// recheck it, so a client that attaches after that reply is still killed.
pub fn killVerified(alloc: Allocator, io: Io, sesh: []const u8, expect: KillExpectation) !void {
    signal.ignoreSigpipe();

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    var dir = try std.Io.Dir.openDirAbsolute(io, cfg.socket_dir, .{});
    defer dir.close(io);
    if (!try socket.sessionExists(io, dir, sesh)) return error.SessionNotFound;

    const fd = ipc.connectSession(socket_path) catch return error.SessionUnresponsive;
    defer lib_posix.close(fd);

    ipc.send(fd, .Info, "") catch return error.SessionUnresponsive;
    var buffer = try ipc.SocketBuffer.init(alloc);
    defer buffer.deinit();
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 1000;
    var polls = [_]lib_posix.pollfd{.{ .fd = fd, .events = lib_posix.POLL.IN, .revents = 0 }};
    const info = wait: while (true) {
        const remaining = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
        if (remaining <= 0) return error.SessionUnresponsive;
        const ready = lib_posix.poll(&polls, @intCast(remaining)) catch return error.SessionUnresponsive;
        if (ready == 0) return error.SessionUnresponsive;
        if ((buffer.read(fd) catch return error.SessionUnresponsive) == 0) return error.SessionUnresponsive;
        while (buffer.next()) |msg| {
            if (msg.header.tag != .Info) continue;
            if (msg.payload.len != @sizeOf(ipc.Info)) return error.SessionUnresponsive;
            break :wait std.mem.bytesToValue(ipc.Info, msg.payload[0..@sizeOf(ipc.Info)]);
        }
    };
    if (!expect.matches(info)) return error.IdentityChanged;

    ipc.send(fd, .Kill, "") catch return error.SessionUnresponsive;
    // The daemon announces its end before it exits. A detach notice, or a
    // close with no notice, means the Kill may not have been handled.
    const end_deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 2000;
    while (true) {
        const remaining = end_deadline - std.Io.Clock.awake.now(io).toMilliseconds();
        if (remaining <= 0) return error.SessionUnresponsive;
        const ready = lib_posix.poll(&polls, @intCast(remaining)) catch return error.SessionUnresponsive;
        if (ready == 0) return error.SessionUnresponsive;
        if ((buffer.read(fd) catch return error.SessionUnresponsive) == 0) return error.SessionUnresponsive;
        while (buffer.next()) |msg| {
            if (msg.header.tag != .SessionEnd or msg.payload.len != @sizeOf(ipc.SessionEnd)) continue;
            const end = std.mem.bytesToValue(ipc.SessionEnd, msg.payload[0..@sizeOf(ipc.SessionEnd)]);
            if (end.reason == .detached) return error.SessionUnresponsive;
            return;
        }
    }
}

test "kill expectation compares every approved field" {
    var info = std.mem.zeroes(ipc.Info);
    info.pid = 41;
    info.created_at = 1700000000;
    info.daemon_pid = 40;
    const expect: KillExpectation = .{ .pid = 41, .created_at = 1700000000, .daemon_pid = 40, .no_clients = true };
    try std.testing.expect(expect.matches(info));

    var changed = info;
    changed.pid = 42;
    try std.testing.expect(!expect.matches(changed));
    changed = info;
    changed.created_at += 1;
    try std.testing.expect(!expect.matches(changed));
    changed = info;
    changed.daemon_pid = 0;
    try std.testing.expect(!expect.matches(changed));
    changed = info;
    changed.clients_len = 1;
    try std.testing.expect(!expect.matches(changed));

    const lenient: KillExpectation = .{ .pid = 41, .created_at = 1700000000 };
    changed = info;
    changed.daemon_pid = 99;
    try std.testing.expect(lenient.matches(changed));
    changed = info;
    changed.clients_len = 1;
    try std.testing.expect(lenient.matches(changed));
}

fn skipCommandEcho(bytes: []const u8, first_line: *bool) []const u8 {
    if (!first_line.*) return bytes;
    const nl = std.mem.indexOfScalar(u8, bytes, '\n') orelse return bytes[bytes.len..];
    first_line.* = false;
    return bytes[nl + 1 ..];
}

test "command echo split across reads" {
    const input = "make; echo ZMX_TASK_COMPLETED:abcd:$?\r\n\x1b[33mwarning\x1b[0m\r\n";
    const expected = "\x1b[33mwarning\x1b[0m\r\n";
    for (1..input.len + 1) |chunk_size| {
        var first_line = true;
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(std.testing.allocator);
        var offset: usize = 0;
        while (offset < input.len) {
            const end = @min(offset + chunk_size, input.len);
            try output.appendSlice(std.testing.allocator, skipCommandEcho(input[offset..end], &first_line));
            offset = end;
        }
        try std.testing.expectEqualStrings(expected, output.items);
    }
}

fn tailInternal(
    alloc: Allocator,
    client_socket_fds: []const i32,
    detached: bool,
    mode: enum { tail, run, run_vt },
    writer: ?*Io.Writer,
) !u8 {
    var poll_fds = try std.ArrayList(lib_posix.pollfd).initCapacity(alloc, client_socket_fds.len + 1);
    defer poll_fds.deinit(alloc);

    var read_buf = try ipc.SocketBuffer.init(alloc);
    defer read_buf.deinit();

    var out_buf = try std.ArrayList(u8).initCapacity(alloc, 4096);
    defer out_buf.deinit(alloc);

    var is_first_line = true;
    var task_complete_code: ?u8 = null;

    while (true) {
        poll_fds.clearRetainingCapacity();

        for (client_socket_fds) |fd| {
            try poll_fds.append(alloc, .{
                .fd = fd,
                .events = lib_posix.POLL.IN,
                .revents = 0,
            });
        }

        if (out_buf.items.len > 0 and writer == null) {
            try poll_fds.append(alloc, .{
                .fd = lib_posix.STDOUT_FILENO,
                .events = lib_posix.POLL.OUT,
                .revents = 0,
            });
        }

        _ = lib_posix.poll(poll_fds.items, -1) catch |err| {
            if (err == error.Interrupted) continue;
            return err;
        };

        for (poll_fds.items) |*poll_fd| {
            if (poll_fd.revents & lib_posix.POLL.IN != 0) {
                const n = read_buf.read(poll_fd.fd) catch |err| {
                    if (err == error.WouldBlock) continue;
                    if (err == error.ConnectionResetByPeer or err == error.BrokenPipe) return 1;
                    return err;
                };
                if (n == 0) {
                    if (task_complete_code) |exit_code| return exit_code;
                    return if (mode == .tail) 0 else 1;
                }

                while (read_buf.next()) |msg| {
                    switch (msg.header.tag) {
                        .Ack => {
                            if (detached) {
                                if (writer) |w| {
                                    try w.writeAll("command sent!\n");
                                } else {
                                    _ = lib_posix.write(lib_posix.STDOUT_FILENO, "command sent!\n") catch {};
                                }
                                return 0;
                            }
                        },
                        .Output => {
                            if (msg.payload.len > 0) {
                                var payload = msg.payload;
                                if (!detached and mode != .tail) {
                                    payload = skipCommandEcho(payload, &is_first_line);
                                }

                                if (payload.len > 0) {
                                    const output = if (mode == .run_vt) payload else util.stripAnsi(alloc, payload) catch continue;
                                    defer if (mode != .run_vt) alloc.free(output);
                                    if (output.len > 0) {
                                        if (writer) |w| {
                                            try w.writeAll(output);
                                        } else {
                                            try out_buf.appendSlice(alloc, output);
                                        }
                                    }
                                }
                            }
                        },
                        .TaskComplete => {
                            task_complete_code = if (msg.payload.len > 0) msg.payload[0] else 0;
                        },
                        .Unsupported => if (ipc.isManagedRefusal(msg.header.tag, msg.payload)) return error.ManagedSession,
                        else => {},
                    }
                }
            }
        }

        if (task_complete_code) |exit_code| {
            if (writer == null) {
                while (out_buf.items.len > 0) {
                    const n = lib_posix.write(lib_posix.STDOUT_FILENO, out_buf.items) catch break;
                    try out_buf.replaceRange(alloc, 0, n, &[_]u8{});
                }
            }
            return exit_code;
        }

        if (writer == null and out_buf.items.len > 0) {
            const n = lib_posix.write(lib_posix.STDOUT_FILENO, out_buf.items) catch |err| blk: {
                if (err == error.WouldBlock) break :blk 0;
                return err;
            };
            if (n > 0) {
                try out_buf.replaceRange(alloc, 0, n, &[_]u8{});
            }
        }

        for (poll_fds.items) |poll_fd| {
            if (poll_fd.revents & (lib_posix.POLL.HUP | lib_posix.POLL.ERR | lib_posix.POLL.NVAL) != 0) {
                // A final TaskComplete can still be queued behind readable output.
                if (poll_fd.revents & lib_posix.POLL.IN != 0) continue;
                return if (mode == .tail) 0 else 1;
            }
        }
    }
}

/// Run a command inside a session in task mode (creating if needed).
/// Returns the command's exit code (or 0 immediately if `opts.detached` is true).
pub fn run(
    alloc: Allocator,
    io: Io,
    name: []const u8,
    command: []const []const u8,
    opts: RunOptions,
) !u8 {
    signal.ignoreSigpipe();
    const sesh = try socket.getSeshName(alloc, name);
    defer alloc.free(sesh);

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    if (has_daemon) {
        var daemon = Daemon.init(io, &cfg, sesh, socket_path);
        daemon.is_task_mode = true;
        if (opts.cwd) |cwd| daemon.setCwd(cwd);
        if (opts.shell) |sh| daemon.shell = sh;
        const is_daemon_proc = try daemon.ensureSession(io, null);
        if (is_daemon_proc) std.process.exit(0);
    }

    var cmd_to_send: ?[]const u8 = null;
    var allocated_cmd: ?[]u8 = null;
    defer if (allocated_cmd) |c| alloc.free(c);

    if (command.len > 0) {
        var cmd_list = std.ArrayList(u8).empty;
        defer cmd_list.deinit(alloc);

        for (command, 0..) |arg, i| {
            if (i > 0) try cmd_list.append(alloc, ' ');
            if (util.shellNeedsQuoting(arg)) {
                const quoted = try util.shellQuote(alloc, arg);
                defer alloc.free(quoted);
                try cmd_list.appendSlice(alloc, quoted);
            } else {
                try cmd_list.appendSlice(alloc, arg);
            }
        }
        try cmd_list.append(alloc, '\r');
        cmd_to_send = try cmd_list.toOwnedSlice(alloc);
        allocated_cmd = @constCast(cmd_to_send.?);
    } else if (opts.stdin_bytes) |bytes| {
        if (bytes.len > 0) {
            var buf = try std.ArrayList(u8).initCapacity(alloc, bytes.len + 1);
            defer buf.deinit(alloc);
            try buf.appendSlice(alloc, bytes);
            if (buf.items[buf.items.len - 1] == '\n') {
                buf.items[buf.items.len - 1] = '\r';
            } else {
                try buf.append(alloc, '\r');
            }
            cmd_to_send = try buf.toOwnedSlice(alloc);
            allocated_cmd = @constCast(cmd_to_send.?);
        }
    }

    if (cmd_to_send == null) return error.CommandRequired;

    const client_sock = try socket.sessionConnect(socket_path);
    defer lib_posix.close(client_sock);

    const term_size = ipc.getTerminalSize(lib_posix.STDOUT_FILENO);
    ipc.sendTerminalSizeMessages(client_sock, .Resize, term_size) catch {};

    ipc.send(client_sock, .Run, cmd_to_send.?) catch |err| switch (err) {
        error.ConnectionResetByPeer, error.BrokenPipe => return 0,
        else => return err,
    };

    const fds = [_]i32{client_sock};
    return tailInternal(alloc, &fds, opts.detached, if (opts.vt) .run_vt else .run, opts.output_writer);
}

/// Wait for one or more task-mode sessions to complete and return aggregate exit code.
pub fn wait(alloc: Allocator, io: Io, names: []const []const u8) !u8 {
    if (names.len == 0) return error.SessionNameRequired;
    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    var matchers = try std.ArrayList(socket.SessionMatch).initCapacity(alloc, names.len);
    defer {
        for (matchers.items) |m| alloc.free(m.name);
        matchers.deinit(alloc);
    }
    for (names) |name| {
        try matchers.append(alloc, try socket.parseSessionArg(alloc, name));
    }

    var agg_exit_code: u8 = 0;
    while (true) {
        agg_exit_code = 0;
        var sessions = try util.get_session_entries(alloc, io, cfg.socket_dir);
        defer {
            for (sessions.items) |s| s.deinit(alloc);
            sessions.deinit(alloc);
        }

        var total: usize = 0;
        var done: usize = 0;

        for (sessions.items) |session| {
            var matched = false;
            for (matchers.items) |m| {
                if (m.matches(session.name)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) continue;
            total += 1;
            if (session.is_error) {
                agg_exit_code = 1;
                done += 1;
            } else if (session.task_ended_at != null) {
                if (session.task_exit_code) |ec| {
                    if (ec != 0) agg_exit_code = ec;
                }
                done += 1;
            }
        }

        if (total > 0 and done == total) return agg_exit_code;
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake);
    }
}

/// Follow live output from one or more sessions, writing plain text to `writer`.
pub fn tail(alloc: Allocator, io: Io, names: []const []const u8, writer: ?*Io.Writer) !u8 {
    if (names.len == 0) return error.SessionNameRequired;
    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    var matchers = try std.ArrayList(socket.SessionMatch).initCapacity(alloc, names.len);
    defer {
        for (matchers.items) |m| alloc.free(m.name);
        matchers.deinit(alloc);
    }
    for (names) |name| {
        try matchers.append(alloc, try socket.parseSessionArg(alloc, name));
    }

    var resolved_names: std.ArrayList([]const u8) = .empty;
    defer {
        for (resolved_names.items) |n| alloc.free(n);
        resolved_names.deinit(alloc);
    }

    var any_prefix = false;
    for (matchers.items) |m| {
        if (m.is_prefix) {
            any_prefix = true;
            break;
        }
    }

    if (any_prefix) {
        var sessions = try util.get_session_entries(alloc, io, cfg.socket_dir);
        defer {
            for (sessions.items) |s| s.deinit(alloc);
            sessions.deinit(alloc);
        }
        for (sessions.items) |s| {
            for (matchers.items) |m| {
                if (m.matches(s.name)) {
                    try resolved_names.append(alloc, try alloc.dupe(u8, s.name));
                    break;
                }
            }
        }
    }

    for (matchers.items) |m| {
        if (!m.is_prefix) {
            try resolved_names.append(alloc, try alloc.dupe(u8, m.name));
        }
    }

    if (resolved_names.items.len == 0) return error.SessionNotFound;

    var fds = try std.ArrayList(i32).initCapacity(alloc, resolved_names.items.len);
    defer {
        for (fds.items) |fd| lib_posix.close(fd);
        fds.deinit(alloc);
    }

    for (resolved_names.items) |session_name| {
        const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, session_name);
        defer alloc.free(socket_path);
        const sock = try socket.sessionConnect(socket_path);
        try fds.append(alloc, sock);
        try ipc.send(sock, .Tail, "");
    }

    return tailInternal(alloc, fds.items, false, .tail, writer);
}

/// Send raw input bytes to a session's PTY (fire-and-forget, like `zmx send`).
pub fn send(alloc: Allocator, io: Io, name: []const u8, bytes: []const u8) !void {
    return sendNamed(alloc, io, name, .Send, bytes);
}

fn sendNamed(alloc: Allocator, io: Io, name: []const u8, tag: ipc.Tag, bytes: []const u8) !void {
    const sesh = try socket.getSeshName(alloc, name);
    defer alloc.free(sesh);

    return sendStandalone(alloc, io, sesh, tag, bytes);
}

// Fire-and-forget requests have no acknowledgement. Check the same socket
// before sending so a managed refusal cannot look like success.
fn sendStandalone(alloc: Allocator, io: Io, sesh: []const u8, tag: ipc.Tag, bytes: []const u8) !void {
    signal.ignoreSigpipe();
    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    var dir = try std.Io.Dir.openDirAbsolute(io, cfg.socket_dir, .{});
    defer dir.close(io);

    const probe_result = ipc.probeSession(alloc, socket_path) catch |err| {
        if (err == error.ConnectionRefused) socket.cleanupStaleSocket(io, dir, sesh);
        return error.SessionUnresponsive;
    };
    defer probe_result.deinit();
    if (probe_result.info.managed == 1) return error.ManagedSession;

    ipc.send(probe_result.fd, tag, bytes) catch |err| switch (err) {
        error.ConnectionResetByPeer, error.BrokenPipe => return,
        else => return err,
    };
}

/// Inject raw bytes directly into a session's display/scrollback (like `zmx print`).
pub fn print(alloc: Allocator, io: Io, name: []const u8, bytes: []const u8) !void {
    return sendNamed(alloc, io, name, .Output, bytes);
}

/// Write `content` to `remote_path` inside the session (like `zmx write`).
pub fn write(alloc: Allocator, io: Io, name: []const u8, remote_path: []const u8, content: []const u8) !void {
    return writeFile(alloc, io, name, remote_path, content);
}

// The CLI passes null to read stdin only after the daemon accepts the probe.
pub fn writeFile(alloc: Allocator, io: Io, name: []const u8, remote_path: []const u8, content: ?[]const u8) !void {
    signal.ignoreSigpipe();
    const sesh = try socket.getSeshName(alloc, name);
    defer alloc.free(sesh);

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    var dir = try std.Io.Dir.openDirAbsolute(io, cfg.socket_dir, .{});
    defer dir.close(io);

    // Retained daemons may broadcast a partial output frame after the probe reply.
    var sb = try ipc.SocketBuffer.init(alloc);
    defer sb.deinit();
    const result = ipc.probeWriteSession(io, socket_path, &sb) catch |err| {
        if (err == error.ConnectionRefused) socket.cleanupStaleSocket(io, dir, sesh);
        if (err == error.ManagedSession) return err;
        return error.SessionUnresponsive;
    };
    defer lib_posix.close(result.fd);

    var wire_buf = try std.ArrayList(u8).initCapacity(alloc, @sizeOf(u32) + remote_path.len + if (content) |bytes| bytes.len else 4096);
    defer wire_buf.deinit(alloc);
    const path_len: u32 = @intCast(remote_path.len);
    try wire_buf.appendSlice(alloc, std.mem.asBytes(&path_len));
    try wire_buf.appendSlice(alloc, remote_path);
    if (content) |bytes| {
        try wire_buf.appendSlice(alloc, bytes);
    } else {
        var tmp: [4096]u8 = undefined;
        while (true) {
            const n = lib_posix.read(lib_posix.STDIN_FILENO, &tmp) catch |err| {
                if (err == error.WouldBlock) break;
                return err;
            };
            if (n == 0) break;
            try wire_buf.appendSlice(alloc, tmp[0..n]);
        }
    }

    try ipc.send(result.fd, if (result.synchronous) .WriteSync else .Write, wire_buf.items);

    while (true) {
        while (sb.next()) |msg| {
            if (msg.header.tag != .Ack) continue;
            if (msg.payload.len == 0 or msg.payload[0] == 0) return;
            if (msg.payload[0] == 255) return error.WriteAlreadyRunning;
            return error.WriteFailed;
        }
        const n = sb.read(result.fd) catch return error.ReadFailed;
        if (n == 0) return error.ConnectionClosed;
    }
}

/// Fetch session scrollback with optional row count.
pub fn historyRange(alloc: Allocator, io: Io, name: []const u8, format: HistoryFormat, scrollback_rows: ?u32) ![]u8 {
    const sesh = try socket.resolveSessionOrEnv(alloc, io, name);
    defer alloc.free(sesh);
    return historyRangeResolved(alloc, io, sesh, format, scrollback_rows);
}

/// Internal entry point for a literal session name already resolved by the caller.
pub fn historyRangeResolved(alloc: Allocator, io: Io, sesh: []const u8, format: HistoryFormat, scrollback_rows: ?u32) ![]u8 {
    signal.ignoreSigpipe();

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    var dir = try std.Io.Dir.openDirAbsolute(io, cfg.socket_dir, .{});
    defer dir.close(io);

    const exists = try socket.sessionExists(io, dir, sesh);
    if (!exists) return error.SessionNotFound;

    const fd = ipc.connectSession(socket_path) catch |err| {
        if (err == error.ConnectionRefused) socket.cleanupStaleSocket(io, dir, sesh);
        return error.SessionUnresponsive;
    };
    defer lib_posix.close(fd);

    const reply_tag: ipc.Tag = if (scrollback_rows != null) .Capture else .History;
    if (scrollback_rows) |rows| {
        var request = std.mem.zeroes(ipc.Capture);
        request.format = @backingInt(format);
        request.rows = rows;
        try ipc.send(fd, .Capture, std.mem.asBytes(&request));
        try ipc.send(fd, .Info, "");
    } else {
        const format_byte = [_]u8{@backingInt(format)};
        try ipc.send(fd, .History, &format_byte);
    }

    var sb = try ipc.SocketBuffer.init(alloc);
    defer sb.deinit();

    while (true) {
        var poll_fds = [_]lib_posix.pollfd{.{ .fd = fd, .events = lib_posix.POLL.IN, .revents = 0 }};
        const poll_result = lib_posix.poll(&poll_fds, 5000) catch return error.Timeout;
        if (poll_result == 0) return error.Timeout;

        const n = sb.read(fd) catch return error.ReadFailed;
        if (n == 0) return error.ConnectionClosed;

        while (sb.next()) |msg| {
            if (ipc.isManagedRefusal(msg.header.tag, msg.payload)) return error.ManagedSession;
            if (msg.header.tag == reply_tag) {
                return alloc.dupe(u8, msg.payload);
            }
            if (scrollback_rows != null and msg.header.tag == .Info) {
                return error.CaptureNotSupported;
            }
        }
    }
}

/// Fetch session scrollback in `.plain`, `.vt`, or `.html` format. Caller owns slice.
pub fn history(alloc: Allocator, io: Io, name: []const u8, format: HistoryFormat) ![]u8 {
    return historyRange(alloc, io, name, format, null);
}

/// Get session labels (all `k=v` pairs if `key == null`, or single value). Caller owns slice.
pub fn get(alloc: Allocator, io: Io, name: []const u8, key: ?[]const u8) ![]u8 {
    const sesh = try socket.resolveSessionOrEnv(alloc, io, name);
    defer alloc.free(sesh);
    return getResolved(alloc, io, sesh, key);
}

/// Internal entry point for a literal session name already resolved by the caller.
pub fn getResolved(alloc: Allocator, io: Io, sesh: []const u8, key: ?[]const u8) ![]u8 {
    signal.ignoreSigpipe();

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    const payload = try ipc.roundTripForTag(alloc, socket_path, .LabelGet, "", .LabelData);
    errdefer alloc.free(payload);

    if (key == null) return payload;

    const val = try label.getLabelValueFromPairs(key.?, payload);
    const result = try alloc.dupe(u8, val);
    alloc.free(payload);
    return result;
}

/// Set or unset (`k=`) space-separated session labels.
pub fn set(alloc: Allocator, io: Io, name: []const u8, kvs: []const u8) !void {
    const sesh = try socket.resolveSessionOrEnv(alloc, io, name);
    defer alloc.free(sesh);
    return setResolved(alloc, io, sesh, kvs);
}

/// Internal entry point for a literal session name already resolved by the caller.
pub fn setResolved(alloc: Allocator, io: Io, sesh: []const u8, kvs: []const u8) !void {
    signal.ignoreSigpipe();
    var it = label.LabelIterator.init(kvs);
    while (it.next()) |kv| {
        try label.assertLabel(kv.key, kv.value);
    }

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    _ = try ipc.roundTripForTag(alloc, socket_path, .LabelSet, kvs, .Ack);
}

/// Clear all labels on a session.
pub fn clear(alloc: Allocator, io: Io, name: []const u8) !void {
    const sesh = try socket.resolveSessionOrEnv(alloc, io, name);
    defer alloc.free(sesh);
    return clearResolved(alloc, io, sesh);
}

/// Internal entry point for a literal session name already resolved by the caller.
pub fn clearResolved(alloc: Allocator, io: Io, sesh: []const u8) !void {
    signal.ignoreSigpipe();

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    _ = try ipc.roundTripForTag(alloc, socket_path, .LabelClear, "", .Ack);
}

/// Get tracked environment variables for the session leader (`zmx print-env`).
pub fn printEnv(alloc: Allocator, io: Io, name: []const u8, key: ?[]const u8) ![]u8 {
    const sesh = try socket.resolveSessionOrEnv(alloc, io, name);
    defer alloc.free(sesh);
    return printEnvResolved(alloc, io, sesh, key);
}

/// Internal entry point for a literal session name already resolved by the caller.
pub fn printEnvResolved(alloc: Allocator, io: Io, sesh: []const u8, key: ?[]const u8) ![]u8 {
    signal.ignoreSigpipe();

    var cfg = try Cfg.init(alloc, io);
    defer cfg.deinit(alloc);

    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, sesh);
    defer alloc.free(socket_path);

    const payload = try ipc.roundTripForTag(alloc, socket_path, .EnvGet, "", .EnvData);

    // A whole-environment query gives this buffer to the caller.
    if (key == null) return payload;
    defer alloc.free(payload);

    // Search for key in payload: lines formatted as "KEY=VALUE\n"
    var lines = std.mem.splitScalar(u8, payload, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, key.?)) {
            if (line.len > key.?.len and line[key.?.len] == '=') {
                const val = line[key.?.len + 1 ..];
                return try alloc.dupe(u8, val);
            }
        }
    }
    return error.EnvVarNotFound;
}

test "verifyExistingSession refuses an absent session without creating it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(directory);
    const path = try std.fs.path.join(alloc, &.{ directory, "absent" });
    defer alloc.free(path);

    try std.testing.expectError(
        error.SessionNotFound,
        verifyExistingSession(alloc, io, directory, "absent", path),
    );
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "absent", .{}));
}

test "verifyExistingSession leaves a non-socket file intact" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(directory);
    const path = try std.fs.path.join(alloc, &.{ directory, "not-a-socket" });
    defer alloc.free(path);
    const file = try tmp.dir.createFile(io, "not-a-socket", .{});
    file.close(io);

    try std.testing.expectError(
        error.SessionNotFound,
        verifyExistingSession(alloc, io, directory, "not-a-socket", path),
    );
    try std.testing.expect((try tmp.dir.statFile(io, "not-a-socket", .{})).kind == .file);
}

test "verifyExistingSession refuses a missing socket directory without creating it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(parent);
    const directory = try std.fs.path.join(alloc, &.{ parent, "missing" });
    defer alloc.free(directory);
    const path = try std.fs.path.join(alloc, &.{ directory, "absent" });
    defer alloc.free(path);

    try std.testing.expectError(
        error.SessionNotFound,
        verifyExistingSession(alloc, io, directory, "absent", path),
    );
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "missing", .{}));
}

test "verifyExistingSession leaves a refused stale socket intact" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const directory = "/tmp";
    const name = try std.fmt.allocPrint(alloc, "zmx-existing-{d}-stale", .{std.c.getpid()});
    defer alloc.free(name);
    const path = try std.fs.path.join(alloc, &.{ directory, name });
    defer alloc.free(path);
    var dir = try std.Io.Dir.openDirAbsolute(io, directory, .{});
    defer dir.close(io);
    dir.deleteFile(io, name) catch {};
    defer dir.deleteFile(io, name) catch {};
    const fd = try socket.createSocket(path);
    lib_posix.close(fd);

    try std.testing.expectError(
        error.SessionUnresponsive,
        verifyExistingSession(alloc, io, directory, name, path),
    );
    try std.testing.expect((try dir.statFile(io, name, .{})).kind == .unix_domain_socket);
}

test "verifyExistingSession preserves filesystem errors for a looping session symlink" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(directory);
    const path = try std.fs.path.join(alloc, &.{ directory, "loop" });
    defer alloc.free(path);
    try tmp.dir.symLink(io, "loop", "loop", .{});

    try std.testing.expectError(
        error.SymLinkLoop,
        verifyExistingSession(alloc, io, directory, "loop", path),
    );
    var target: [16]u8 = undefined;
    const length = try tmp.dir.readLink(io, "loop", &target);
    try std.testing.expectEqualStrings("loop", target[0..length]);
}

test "verifyExistingSession accepts a responsive daemon" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const directory = "/tmp";
    const name = try std.fmt.allocPrint(alloc, "zmx-existing-{d}-live", .{std.c.getpid()});
    defer alloc.free(name);
    const path = try std.fs.path.join(alloc, &.{ directory, name });
    defer alloc.free(path);
    var dir = try std.Io.Dir.openDirAbsolute(io, directory, .{});
    defer dir.close(io);
    dir.deleteFile(io, name) catch {};
    defer dir.deleteFile(io, name) catch {};
    const server_fd = try socket.createSocket(path);
    defer lib_posix.close(server_fd);

    const child = try lib_posix.fork();
    if (child == 0) {
        var ready = [_]lib_posix.pollfd{.{ .fd = server_fd, .events = lib_posix.POLL.IN, .revents = 0 }};
        if ((lib_posix.poll(&ready, 1000) catch lib_posix.exit(2)) == 0) lib_posix.exit(2);
        const client_fd = lib_posix.accept(server_fd, null, null, lib_posix.SOCK.CLOEXEC) catch lib_posix.exit(2);
        defer lib_posix.close(client_fd);
        var info = std.mem.zeroes(ipc.Info);
        info.pid = 123;
        info.daemon_pid = 456;
        info.created_at = 789;
        ipc.send(client_fd, .Info, std.mem.asBytes(&info)) catch lib_posix.exit(3);
        ipc.send(client_fd, .LabelData, "") catch lib_posix.exit(4);
        lib_posix.exit(0);
    }

    const client_fd = blk: {
        var probe = try verifyExistingSession(alloc, io, directory, name, path);
        defer probe.deinit();
        try std.testing.expectEqual(@as(i32, 123), probe.info.pid);
        try std.testing.expectEqual(@as(i32, 456), probe.info.daemon_pid);
        try std.testing.expectEqual(@as(u64, 789), probe.info.created_at);
        const fd = probe.takeFd();
        try std.testing.expectEqual(@as(i32, -1), probe.fd);
        break :blk fd;
    };
    defer lib_posix.close(client_fd);
    _ = try lib_posix.fcntl(client_fd, lib_posix.F.GETFD, 0);
    const result = lib_posix.waitpid(child, 0);
    try std.testing.expectEqual(@as(u32, 0), result.status);
}
