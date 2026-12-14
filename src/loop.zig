const std = @import("std");
const ipc = @import("ipc.zig");
const log = @import("log.zig");
const util = @import("util.zig");
const cross = @import("cross");
const socket = @import("socket.zig");
const label = @import("label.zig");
const lib_posix = @import("posix.zig");
const Cfg = @import("cfg.zig");
const signal = @import("signal.zig");
const assert = std.debug.assert;
const daemonize = @import("daemonize.zig");
const builtin = @import("builtin");
const status = @import("status.zig");
const cwd_mod = @import("cwd.zig");
const terminal = @import("terminal.zig");
const ghostty_vt = terminal.ghostty_vt;
const managed = @import("managed.zig");

/// clientLoop sends ipc commands to its corresponding daemon.  It uses poll() as its non-blocking
/// mechanism. It will send stdin to the daemon and receive stdout from the daemon.
pub fn clientLoop(
    client_sock_fd: i32,
    env_str: []const u8,
    status_cfg: status.StatusConfig,
    session_name: []const u8,
    io: std.Io,
) !ClientResult {
    std.log.info("client loop fd={d}", .{client_sock_fd});
    const gpa: std.mem.Allocator = blk: {
        if (builtin.mode == .debug) {
            const GPA = std.heap.DebugAllocator(.{});
            const Static = struct {
                var gpa: GPA = .{};
            };
            break :blk Static.gpa.allocator();
        }
        break :blk std.heap.c_allocator;
    };
    defer lib_posix.close(client_sock_fd);

    try signal.openSignalPipe();
    defer signal.closeSignalPipe();
    const handlers = [_]signal.WakeHandler{
        signal.installWakeHandler(@backingInt(lib_posix.SIG.WINCH)),
        signal.installWakeHandler(@backingInt(lib_posix.SIG.TERM)),
        signal.installWakeHandler(@backingInt(lib_posix.SIG.HUP)),
        signal.installWakeHandler(@backingInt(lib_posix.SIG.INT)),
    };
    // Restore the caller's handlers before closing their wake pipe. Otherwise
    // Ctrl C (SIGINT), SIGTERM, and SIGHUP would reach handlers that can no
    // longer wake the client. These signals could not stop it while its
    // terminal is being attached to another session.
    defer for (handlers) |handler| handler.restore();

    // Make socket non-blocking to avoid blocking on writes
    var sock_flags = try lib_posix.fcntl(client_sock_fd, lib_posix.F.GETFL, 0);
    sock_flags |= lib_posix.O_NONBLOCK;
    _ = try lib_posix.fcntl(client_sock_fd, lib_posix.F.SETFL, sock_flags);

    // Buffer for outgoing socket writes
    var sock_write_buf = try std.ArrayList(u8).initCapacity(gpa, 4096);
    defer sock_write_buf.deinit(gpa);

    if (env_str.len > 0) {
        try ipc.appendMessage(gpa, &sock_write_buf, .EnvSet, env_str);
    }

    // Send init message with terminal size (buffered)
    const size = ipc.getTerminalSize(lib_posix.STDOUT_FILENO);
    try ipc.appendTerminalSizeMessages(gpa, &sock_write_buf, .Init, size);

    var poll_fds = try std.ArrayList(lib_posix.pollfd).initCapacity(gpa, 4);
    defer poll_fds.deinit(gpa);

    var read_buf = try ipc.SocketBuffer.init(gpa);
    defer read_buf.deinit();

    var stdout_buf = try std.ArrayList(u8).initCapacity(gpa, 4096);
    defer stdout_buf.deinit(gpa);
    var stdout_offset: usize = 0;
    var pause_output = false;

    const stdin_fd = lib_posix.STDIN_FILENO;

    // Make stdin non-blocking. O_NONBLOCK is set on the open file description,
    // which is shared with the parent shell; restore on exit to avoid
    // corrupting the parent's stdin.
    const stdin_orig_flags = try lib_posix.fcntl(stdin_fd, lib_posix.F.GETFL, 0);
    _ = try lib_posix.fcntl(stdin_fd, lib_posix.F.SETFL, stdin_orig_flags | lib_posix.O_NONBLOCK);
    defer _ = lib_posix.fcntl(stdin_fd, lib_posix.F.SETFL, stdin_orig_flags) catch {};

    // stdout may be a separate pipe rather than the same terminal as stdin.
    const stdout_fd = lib_posix.STDOUT_FILENO;
    const stdout_flags = try lib_posix.fcntl(stdout_fd, lib_posix.F.GETFL, 0);
    _ = try lib_posix.fcntl(stdout_fd, lib_posix.F.SETFL, stdout_flags | lib_posix.O_NONBLOCK);
    defer _ = lib_posix.fcntl(stdout_fd, lib_posix.F.SETFL, stdout_flags) catch {};

    // Output and SessionEnd can share a single read. Flush whatever stdout
    // still accepts before restoring its flags, without waiting on a stalled pipe.
    defer {
        while (stdout_offset < stdout_buf.items.len) {
            const n = lib_posix.write(stdout_fd, stdout_buf.items[stdout_offset..]) catch break;
            if (n == 0) break;
            stdout_offset += n;
        }
    }

    const detach_key_disabled = util.isDetachKeyDisabled();
    var saw_session_end = false;

    const emitSessionEnd = struct {
        fn call(
            alloc: std.mem.Allocator,
            cfg: status.StatusConfig,
            session: []const u8,
            reason: ipc.SessionEndReason,
            code: i32,
            emitted: *bool,
            event_io: std.Io,
        ) void {
            if (emitted.*) return;
            status.StatusFile.emitSessionEnd(
                alloc,
                cfg,
                reason.statusString(),
                code,
                session,
                @intCast(std.Io.Timestamp.now(event_io, .real).toSeconds()),
            ) catch |err| std.log.warn("failed to emit session-end status: {s}", .{@errorName(err)});
            emitted.* = true;
        }
    }.call;

    while (true) {
        poll_fds.clearRetainingCapacity();

        try poll_fds.append(gpa, .{
            .fd = stdin_fd,
            .events = lib_posix.POLL.IN,
            .revents = 0,
        });

        // Poll socket for read, and also for write if we have pending data
        // Leave room for a complete replay frame. Stop pulling live data
        // while the terminal is blocked, but keep servicing input and resize.
        const pending = stdout_buf.items.len - stdout_offset;
        if (pending >= 1024 * 1024) pause_output = true;
        if (pending <= 512 * 1024) pause_output = false;
        var sock_events: i16 = if (pause_output) 0 else lib_posix.POLL.IN;
        if (sock_write_buf.items.len > 0) {
            sock_events |= lib_posix.POLL.OUT;
        }
        try poll_fds.append(gpa, .{
            .fd = client_sock_fd,
            .events = sock_events,
            .revents = 0,
        });

        try poll_fds.append(gpa, .{ .fd = signal.sig_pipe[0], .events = lib_posix.POLL.IN, .revents = 0 });

        if (stdout_offset < stdout_buf.items.len) {
            try poll_fds.append(gpa, .{
                .fd = lib_posix.STDOUT_FILENO,
                .events = lib_posix.POLL.OUT,
                .revents = 0,
            });
        }

        _ = try lib_posix.poll(poll_fds.items, -1);

        if (poll_fds.items[2].revents & lib_posix.POLL.IN != 0) {
            try signal.drainSignalPipe();
            const next_size = ipc.getTerminalSize(lib_posix.STDOUT_FILENO);
            try ipc.appendTerminalSizeMessages(gpa, &sock_write_buf, .Resize, next_size);
        }

        // Handle stdin -> socket (Input)
        const inp_flags = (lib_posix.POLL.IN | lib_posix.POLL.HUP | lib_posix.POLL.ERR | lib_posix.POLL.NVAL);
        if (poll_fds.items[0].revents & inp_flags != 0) {
            var buf: [4096]u8 = undefined;
            const n_opt: ?usize = lib_posix.read(stdin_fd, &buf) catch |err| blk: {
                if (err == error.WouldBlock) break :blk null;
                return err;
            };

            if (n_opt) |n| {
                if (n > 0) {
                    // Check for detach sequences (ctrl+\ as first byte or Kitty escape sequence)
                    if (!detach_key_disabled and util.isCtrlBackslash(buf[0..n])) {
                        std.log.info("detach key detected", .{});
                        try ipc.appendMessage(gpa, &sock_write_buf, .Detach, "");
                    } else {
                        try ipc.appendMessage(gpa, &sock_write_buf, .Input, buf[0..n]);
                    }
                } else {
                    std.log.info("eof stdin", .{});
                    // EOF on stdin
                    return ClientResult{ .kind = .detach, .session_name = null };
                }
            }
        }

        // Handle socket read (incoming Output messages from daemon)
        // HUP can arrive while stdout backpressure has disabled POLLIN.
        // The peer has closed, so the remaining socket tail is finite.
        const hung_up = poll_fds.items[1].revents & lib_posix.POLL.HUP != 0;
        if (hung_up or poll_fds.items[1].revents & lib_posix.POLL.IN != 0) {
            const n = read_buf.read(client_sock_fd) catch |err| {
                if (err == error.WouldBlock) continue;
                if (err == error.ConnectionResetByPeer or err == error.BrokenPipe) {
                    return ClientResult{ .kind = .detach, .session_name = null, .lost_connection = true };
                }
                std.log.err("daemon read err={s}", .{@errorName(err)});
                return err;
            };
            if (n == 0) {
                std.log.info("server closed connection", .{});
                return ClientResult{ .kind = .detach, .session_name = null, .lost_connection = true };
            }

            while (read_buf.next()) |msg| {
                switch (msg.header.tag) {
                    .Output => {
                        if (msg.payload.len > 0) {
                            try stdout_buf.appendSlice(gpa, msg.payload);
                        }
                    },
                    .Resize => {
                        // daemon is asking for the client's window size usually in response
                        // to this client being set as leader.
                        const next_size = ipc.getTerminalSize(lib_posix.STDOUT_FILENO);
                        try ipc.appendTerminalSizeMessages(gpa, &sock_write_buf, .Resize, next_size);
                    },
                    .Switch => {
                        std.log.info("switch session", .{});
                        // Payload format: "session_name\ncwd" from the daemon
                        const newline_idx = std.mem.indexOfScalar(u8, msg.payload, '\n') orelse {
                            // No cwd provided (backward compat or old daemon)
                            return ClientResult{ .kind = .switch_session, .session_name = try gpa.dupe(u8, msg.payload) };
                        };
                        return ClientResult{
                            .kind = .switch_session,
                            .session_name = try gpa.dupe(u8, msg.payload[0..newline_idx]),
                            .cwd = if (newline_idx + 1 < msg.payload.len) try gpa.dupe(u8, msg.payload[newline_idx + 1 ..]) else null,
                        };
                    },
                    .SessionEnd => {
                        // The status event can tear down the surface immediately.
                        // Let a recovering pipe catch up before publishing it.
                        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 500;
                        var writable = [_]lib_posix.pollfd{.{ .fd = stdout_fd, .events = lib_posix.POLL.OUT, .revents = 0 }};
                        while (stdout_offset < stdout_buf.items.len) {
                            const remaining = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
                            if (remaining <= 0 or (lib_posix.poll(&writable, @intCast(remaining)) catch break) == 0) break;
                            const n_written = lib_posix.write(stdout_fd, stdout_buf.items[stdout_offset..]) catch break;
                            if (n_written == 0) break;
                            stdout_offset += n_written;
                        }
                        if (msg.payload.len == @sizeOf(ipc.SessionEnd)) {
                            const end = std.mem.bytesToValue(ipc.SessionEnd, msg.payload[0..@sizeOf(ipc.SessionEnd)]);
                            emitSessionEnd(gpa, status_cfg, session_name, end.reason, end.code, &saw_session_end, io);
                        } else {
                            emitSessionEnd(gpa, status_cfg, session_name, .unknown, 0, &saw_session_end, io);
                        }
                        return ClientResult{ .kind = .detach, .session_name = null };
                    },
                    else => {},
                }
            }
        }

        // Handle socket write (flush buffered messages to daemon)
        if (!hung_up and poll_fds.items[1].revents & lib_posix.POLL.OUT != 0) {
            if (sock_write_buf.items.len > 0) {
                const n = lib_posix.write(client_sock_fd, sock_write_buf.items) catch |err| blk: {
                    if (err == error.WouldBlock) break :blk 0;
                    if (err == error.ConnectionResetByPeer or err == error.BrokenPipe) {
                        std.log.info("connection reset or broken pipe", .{});
                        return ClientResult{ .kind = .detach, .session_name = null, .lost_connection = true };
                    }
                    return err;
                };
                if (n > 0) {
                    try sock_write_buf.replaceRange(gpa, 0, n, &[_]u8{});
                }
            }
        }

        if (poll_fds.items.len > 3 and poll_fds.items[3].revents & (lib_posix.POLL.HUP | lib_posix.POLL.ERR | lib_posix.POLL.NVAL) != 0) {
            return error.BrokenPipe;
        }
        const unwritten = stdout_buf.items[stdout_offset..];
        if (unwritten.len > 0) {
            const n = lib_posix.write(lib_posix.STDOUT_FILENO, unwritten) catch |err| blk: {
                if (err == error.WouldBlock) break :blk 0;
                return err;
            };
            if (n > 0) {
                stdout_offset += n;
                if (stdout_offset >= stdout_buf.items.len - stdout_offset) {
                    stdout_buf.replaceRangeAssumeCapacity(0, stdout_offset, &.{});
                    stdout_offset = 0;
                }
            }
        }

        if (hung_up) continue;
        if (poll_fds.items[1].revents & (lib_posix.POLL.ERR | lib_posix.POLL.NVAL) != 0) {
            std.log.info("poll hup|err|nval", .{});
            return ClientResult{ .kind = .detach, .session_name = null, .lost_connection = true };
        }
    }
}

/// A watch client never sends Init, stdin, focus, resize or terminal replies.
/// No legacy fallback: an old daemon cannot acknowledge this capability.
pub fn watchSession(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const fd = try ipc.connectSession(path);
    defer lib_posix.close(fd);
    const request = [_]u8{ 1, 1, 24, 0, 80, 0 };
    try ipc.send(fd, .AttachRole, &request);
    var buffer = try ipc.SocketBuffer.init(gpa);
    defer buffer.deinit();
    var polls = [_]lib_posix.pollfd{.{ .fd = fd, .events = lib_posix.POLL.IN, .revents = 0 }};
    var accepted = false;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 1000;
    while (true) {
        const remaining = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
        if (!accepted and remaining <= 0) return error.WatchUnsupported;
        const ready = try lib_posix.poll(&polls, if (accepted) -1 else @intCast(@min(remaining, 50)));
        if (ready == 0) continue;
        const count = buffer.read(fd) catch |err| {
            if (accepted and (err == error.ConnectionResetByPeer or err == error.BrokenPipe)) return error.WatchInterrupted;
            return err;
        };
        if (count == 0) {
            if (!accepted) return error.WatchUnsupported;
            return error.WatchInterrupted;
        }
        while (buffer.next()) |msg| {
            switch (msg.header.tag) {
                .AttachAccepted => {
                    if (msg.payload.len != 16) return error.WatchUnsupported;
                    accepted = true;
                },
                .Output => {
                    // Busy legacy daemons can broadcast before the handshake.
                    // Do not render anything until capability acceptance.
                    if (!accepted) continue;
                    var offset: usize = 0;
                    while (offset < msg.payload.len) {
                        const n = try lib_posix.write(lib_posix.STDOUT_FILENO, msg.payload[offset..]);
                        if (n == 0) return error.BrokenPipe;
                        offset += n;
                    }
                },
                .Authority => {
                    if (!accepted or msg.payload.len != 20) return error.WatchUnsupported;
                    std.debug.print("watch: leader={d} grid={d}x{d} epoch={d}\n", .{
                        std.mem.readInt(u64, msg.payload[0..8], .little),
                        std.mem.readInt(u16, msg.payload[18..20], .little),
                        std.mem.readInt(u16, msg.payload[16..18], .little),
                        std.mem.readInt(u64, msg.payload[8..16], .little),
                    });
                },
                .SessionEnd => {
                    if (!accepted) return error.WatchUnsupported;
                    if (msg.payload.len != @sizeOf(ipc.SessionEnd)) return error.WatchInterrupted;
                    // Detach ends the subscription while the session keeps running.
                    const reason = msg.payload[@offsetOf(ipc.SessionEnd, "reason")];
                    if (reason != @backingInt(ipc.SessionEndReason.shell_exit) and
                        reason != @backingInt(ipc.SessionEndReason.daemon_died)) return error.WatchInterrupted;
                    return;
                },
                .Unsupported => if (ipc.isManagedRefusal(msg.header.tag, msg.payload)) return error.ManagedSession,
                else => {},
            }
        }
    }
}

fn initTerminal(gpa: std.mem.Allocator, io: std.Io, size: ipc.TerminalSize, cfg: *const Cfg) !ghostty_vt.Terminal {
    return ghostty_vt.Terminal.init(io, gpa, .{
        .cols = size.cols,
        .rows = size.rows,
        .max_scrollback_lines = cfg.max_scrollback_lines,
        .max_scrollback_bytes = null, // Let the line limit control scrollback.
    });
}

/// dameonLoop is what the daemon runs to send and receive ipc commands from its corresponding
/// clients.  It uses poll() as its non-blocking mechanism.
fn daemonLoop(daemon: *Daemon, gpa: std.mem.Allocator, io: std.Io, server_sock_fd: lib_posix.socket_t, pty_fd: i32) !void {
    std.log.info("daemon started session={s} pty_fd={d}", .{ daemon.session_name, pty_fd });

    try signal.openSignalPipe();
    _ = signal.installWakeHandler(@backingInt(lib_posix.SIG.TERM));
    var poll_fds = try std.ArrayList(lib_posix.pollfd).initCapacity(gpa, 8);
    defer poll_fds.deinit(gpa);

    const init_size = ipc.getTerminalSize(pty_fd);
    daemon.grid = .{ .rows = init_size.rows, .cols = init_size.cols };
    daemon.creator_pending = !daemon.is_task_mode;
    var term = try initTerminal(gpa, io, init_size, daemon.cfg);
    defer term.deinit(gpa);
    var vt_stream = term.vtStream();
    defer vt_stream.deinit();

    // Carries the tail of the previous PTY read so the task-exit marker
    // search below can see across a read() boundary. Sized to comfortably
    // hold "ZMX_TASK_COMPLETED:" (19 bytes) plus a u8 exit code and CRLF.
    var marker_carry: [32]u8 = undefined;
    var marker_carry_len: usize = 0;

    var had_terminal_client = daemon.hasTerminalClient();

    daemon_loop: while (daemon.running) {
        daemon.now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
        daemon.expireRecoveryGrace(gpa);
        // The PTY is nonblocking. Empty takeover/resize barriers must run even
        // when its input buffer is full; a partial batch still holds the head.
        try daemon.flushOperations(gpa, pty_fd, &term);

        // If the program asked for focus reports (DECSET 1004), send focus-out
        // when the last attached client leaves and focus-in when one returns,
        // as a terminal would when its window loses/gains focus.
        const has_terminal_client = daemon.hasTerminalClient();
        if (has_terminal_client != had_terminal_client and term.modes.get(.focus_event)) {
            daemon.queuePtyInput(gpa, if (has_terminal_client) "\x1b[I" else "\x1b[O");
        }
        had_terminal_client = has_terminal_client;

        poll_fds.clearRetainingCapacity();

        try poll_fds.append(gpa, .{
            .fd = server_sock_fd,
            .events = lib_posix.POLL.IN,
            .revents = 0,
        });

        var pty_events: i16 = lib_posix.POLL.IN;
        if (daemon.hasWritableOperations(pty_fd, &term)) {
            pty_events |= lib_posix.POLL.OUT;
        }
        try poll_fds.append(gpa, .{
            .fd = pty_fd,
            .events = pty_events,
            .revents = 0,
        });

        try poll_fds.append(gpa, .{ .fd = signal.sig_pipe[0], .events = lib_posix.POLL.IN, .revents = 0 });

        for (daemon.clients.items) |client| {
            var events: i16 = lib_posix.POLL.IN;
            if (client.has_pending_output) {
                events |= lib_posix.POLL.OUT;
            }
            try poll_fds.append(gpa, .{
                .fd = client.socket_fd,
                .events = events,
                .revents = 0,
            });
        }

        const recovery_timeout: i32 = if (daemon.recovery_deadline_ms) |deadline|
            @intCast(std.math.clamp(deadline - daemon.now_ms, 0, LEADER_GRACE_MS))
        else
            -1;
        const timeout = if (daemon.pending_write != null and (recovery_timeout < 0 or recovery_timeout > 1000)) 1000 else recovery_timeout;
        _ = try lib_posix.poll(poll_fds.items, timeout);
        daemon.now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
        if (daemon.pending_write != null) try daemon.checkWriteDeadline(gpa, daemon.now_ms);

        if (poll_fds.items[2].revents & lib_posix.POLL.IN != 0) {
            signal.drainSignalPipe() catch {};
            std.log.info(
                "SIGTERM received, shutting down gracefully session={s}",
                .{daemon.session_name},
            );
            daemon.broadcastSessionEnd(gpa, &poll_fds, .daemon_died, 0);
            break :daemon_loop;
        }

        if (poll_fds.items[0].revents & (lib_posix.POLL.ERR | lib_posix.POLL.HUP | lib_posix.POLL.NVAL) != 0) {
            std.log.err("server socket error revents={d}", .{poll_fds.items[0].revents});
            break :daemon_loop;
        } else if (poll_fds.items[0].revents & lib_posix.POLL.IN != 0) {
            const client_fd = try lib_posix.accept(
                server_sock_fd,
                null,
                null,
                lib_posix.SOCK.NONBLOCK | lib_posix.SOCK.CLOEXEC,
            );
            const client = try gpa.create(Client);
            client.* = Client{
                .alloc = gpa,
                .socket_fd = client_fd,
                .attachment_id = daemon.next_attachment_id,
                .read_buf = try ipc.SocketBuffer.init(gpa),
                .write_buf = undefined,
            };
            daemon.next_attachment_id += 1;
            // 64KB initial capacity lets ~15 broadcast cycles (N_TTY_BUF_SIZE reads
            // * header) accumulate before the first ArrayList growth. The write
            // buffer is userspace-only: it drains via POLLOUT to the client socket,
            // which has no corresponding kernel-imposed per-write limit.
            client.write_buf = try std.ArrayList(u8).initCapacity(client.alloc, 65536);
            try daemon.clients.append(gpa, client);
            std.log.info(
                "client connected fd={d} total={d}",
                .{ client_fd, daemon.clients.items.len },
            );
        }

        const inp_flags = lib_posix.POLL.IN | lib_posix.POLL.HUP | lib_posix.POLL.ERR | lib_posix.POLL.NVAL;
        if (poll_fds.items[1].revents & inp_flags != 0) {
            // Read from PTY. Buffer is sized to N_TTY_BUF_SIZE (4096): the hard
            // kernel limit for the N_TTY line discipline. A larger buffer doesn't
            // help: each read() from a PTY master returns at most 4096 bytes
            // regardless of the userspace buffer size.
            var buf: [4096]u8 = undefined;
            const n_opt: ?usize = lib_posix.read(pty_fd, &buf) catch |err| blk: {
                if (err == error.WouldBlock) break :blk null;
                break :blk 0;
            };

            if (n_opt) |n| {
                if (n == 0) {
                    // EOF normally means the PTY child is exiting. Give it a
                    // short non-blocking grace period so we can publish its real
                    // status without hanging forever on a process that closed
                    // stdio but kept running.
                    var wait_result = lib_posix.waitpid(daemon.pid, cross.WNOHANG);
                    var reap_polls: u8 = 0;
                    while (wait_result.pid != daemon.pid and reap_polls < 100) : (reap_polls += 1) {
                        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .real) catch {};
                        wait_result = lib_posix.waitpid(daemon.pid, cross.WNOHANG);
                    }
                    if (wait_result.pid != daemon.pid) {
                        lib_posix.kill(-daemon.pid, lib_posix.SIG.KILL) catch {};
                        wait_result = lib_posix.waitpid(daemon.pid, 0);
                    }
                    daemon.child_reaped = true;
                    const signal_bits = wait_result.status & 0x7f;
                    const code: i32 = if (signal_bits == 0)
                        @intCast((wait_result.status >> 8) & 0xff)
                    else
                        128 + @as(i32, @intCast(signal_bits));
                    std.log.info("shell exited pty_fd={d} code={d}", .{ pty_fd, code });
                    daemon.broadcastSessionEnd(gpa, &poll_fds, .shell_exit, code);
                    break :daemon_loop;
                } else {
                    // Feed PTY output to terminal emulator for state tracking
                    vt_stream.nextSlice(buf[0..n]);
                    daemon.setPwd(&term);
                    daemon.has_pty_output = true;

                    // With no leader, answer DA queries even when legacy
                    // followers are attached: their replies lack authority.
                    // This prevents fish from waiting 10s for unanswered DA1.
                    if (daemon.leader_client_fd == null and daemon.queued_bytes < Daemon.PTY_WRITE_BUF_MAX) {
                        var replies: std.ArrayList(u8) = .empty;
                        defer replies.deinit(gpa);
                        util.respondToDeviceAttributes(gpa, &replies, buf[0..n]);
                        if (replies.items.len > 0) {
                            daemon.queueOperation(gpa, .{ .kind = .reply, .epoch = daemon.authority_epoch, .data = replies.items }) catch {};
                        }
                    }

                    // In run mode, scan output for exit code marker. The marker
                    // can straddle two PTY reads (more likely under a throttled
                    // scheduler, e.g. containers), so prepend the tail carried
                    // over from the previous read before searching.
                    if (daemon.is_task_mode and daemon.task_exit_code == null) {
                        var scan_buf: [marker_carry.len + buf.len]u8 = undefined;
                        @memcpy(scan_buf[0..marker_carry_len], marker_carry[0..marker_carry_len]);
                        @memcpy(scan_buf[marker_carry_len..][0..n], buf[0..n]);
                        const scan_len = marker_carry_len + n;

                        if (try util.findTaskExitMarker(scan_buf[0..scan_len], daemon.task_id)) |exit_code| {
                            daemon.task_exit_code = exit_code;
                            daemon.task_ended_at = @intCast(std.Io.Timestamp.now(io, .real).toSeconds());

                            std.log.info("task completed exit_code={d}", .{exit_code});

                            // A passive tail may be behind on output, but it
                            // still needs the one terminal task notification.
                            for (daemon.clients.items) |c| {
                                if (!c.wants_output and (c.has_request or daemon.isManaged())) continue;
                                ipc.appendMessage(gpa, &c.write_buf, .TaskComplete, &[_]u8{exit_code}) catch {};
                                c.has_pending_output = true;
                            }
                        }

                        marker_carry_len = @min(marker_carry.len, scan_len);
                        @memcpy(
                            marker_carry[0..marker_carry_len],
                            scan_buf[scan_len - marker_carry_len .. scan_len],
                        );
                    }

                    try daemon.scanWriteMarkers(gpa, buf[0..n]);

                    // Broadcast data to subscribed clients.
                    for (daemon.clients.items) |client| {
                        if (!client.receivesOutput(daemon.isManaged())) continue;
                        ipc.appendMessage(gpa, &client.write_buf, .Output, buf[0..n]) catch |err| {
                            std.log.warn(
                                "failed to buffer output for client err={s}",
                                .{@errorName(err)},
                            );
                            continue;
                        };
                        client.has_pending_output = true;
                    }
                }
            }
        }

        if (poll_fds.items[1].revents & lib_posix.POLL.OUT != 0) {
            try daemon.flushOperations(gpa, pty_fd, &term);
        }

        var i: usize = daemon.clients.items.len;
        // Only iterate over clients that were present when poll_fds was constructed
        // poll_fds contains [server, pty, sig_pipe, client0, client1, ...]
        // So number of clients in poll_fds is poll_fds.items.len - 3
        const num_polled_clients = poll_fds.items.len - 3;
        if (i > num_polled_clients) {
            // If we have more clients than polled (i.e. we just accepted one), start from the
            // polled ones
            i = num_polled_clients;
        }

        clients_loop: while (i > 0) {
            i -= 1;
            const client = daemon.clients.items[i];
            const revents = poll_fds.items[i + 3].revents;

            // Only remove clients in the reverse pass so poll indices stay valid.
            if (client.overOutputBudget()) {
                _ = daemon.closeClient(gpa, client, i, false);
                continue;
            }

            if (revents & lib_posix.POLL.IN != 0) {
                const n = client.read_buf.read(client.socket_fd) catch |err| {
                    if (err == error.WouldBlock) continue;
                    std.log.debug(
                        "client read err={s} fd={d}",
                        .{ @errorName(err), client.socket_fd },
                    );
                    const last = daemon.closeClient(gpa, client, i, false);
                    if (last) break :daemon_loop;
                    continue;
                };

                if (n == 0) {
                    // Client closed connection
                    const last = daemon.closeClient(gpa, client, i, false);
                    if (last) break :daemon_loop;
                    continue;
                }

                while (client.read_buf.next()) |msg| {
                    if (client.overOutputBudget()) {
                        _ = daemon.closeClient(gpa, client, i, false);
                        continue :clients_loop;
                    }
                    client.has_request = true;
                    if (!daemon.allowsManagedRequest(client, msg.header.tag, msg.payload)) {
                        try ipc.appendMessage(gpa, &client.write_buf, .Unsupported, ipc.managed_refusal);
                        // Older run and tail clients ignore Unsupported and wait for completion.
                        if (msg.header.tag == .Run or msg.header.tag == .Tail) {
                            try ipc.appendMessage(gpa, &client.write_buf, .TaskComplete, &.{1});
                        }
                        client.has_pending_output = true;
                        continue;
                    }
                    if (!daemon.allowed(client, msg.header.tag)) continue;
                    if (client.role == .pending) {
                        switch (msg.header.tag) {
                            .Send, .Run, .Write, .WriteSync, .Output, .Tail => {
                                client.role = .automation;
                                client.creation_eligible = false;
                            },
                            else => {},
                        }
                    }
                    switch (msg.header.tag) {
                        .AttachRole, .Authority, .UserBatch, .TerminalReply, .TakeOver, .RequestedSize, .Downgrade => daemon.handleTyped(gpa, client, &term, msg.header.tag, msg.payload) catch |err| {
                            if (err != error.InputQueueFull) return err;
                            if (msg.header.tag == .AttachRole) {
                                _ = daemon.closeClient(gpa, client, i, false);
                                continue :clients_loop;
                            }
                            std.log.warn("typed operation rejected: queue full", .{});
                        },
                        .Input => daemon.handleInput(gpa, client, &term, msg.payload) catch |err| {
                            if (err != error.InputQueueFull) return err;
                        },
                        .Send => daemon.handleSend(gpa, msg.payload),
                        .Output => try daemon.handleOutput(gpa, msg.payload, &term, &vt_stream),
                        .Init => daemon.handleInit(gpa, client, pty_fd, &term, msg.payload) catch |err| {
                            if (err != error.InputQueueFull) return err;
                            _ = daemon.closeClient(gpa, client, i, false);
                            continue :clients_loop;
                        },
                        .Switch => try daemon.handleSwitch(gpa, msg.payload),
                        .Resize => daemon.handleResize(gpa, client, pty_fd, &term, msg.payload) catch |err| {
                            if (err != error.InputQueueFull) return err;
                        },
                        .ResizePixels => daemon.handleResizePixels(gpa, client, msg.payload) catch |err| {
                            if (err != error.InputQueueFull) return err;
                        },
                        .Detach => {
                            daemon.handleDetach(gpa, client, i);
                            break :clients_loop;
                        },
                        .DetachAll => {
                            daemon.handleDetachAll(gpa);
                            break :clients_loop;
                        },
                        .Kill => {
                            daemon.broadcastSessionEnd(gpa, &poll_fds, .daemon_died, 0);
                            break :daemon_loop;
                        },
                        .Info => if (std.mem.eql(u8, msg.payload, ipc.write_capability_query)) {
                            try ipc.appendMessage(gpa, &client.write_buf, .WriteSyncAvailable, "");
                            client.has_pending_output = true;
                        } else try daemon.handleInfo(gpa, client, &term),
                        .LabelGet => try daemon.handleLabelGet(gpa, client),
                        .LabelSet => try daemon.handleLabelSet(gpa, client, msg.payload),
                        .LabelClear => try daemon.handleLabelClear(gpa, client),
                        .EnvGet => try daemon.handleEnvGet(gpa, client),
                        .EnvSet => try daemon.handleEnvSet(gpa, client, msg.payload),
                        .History => try daemon.handleHistory(gpa, client, &term, msg.payload),
                        .CwdQuery => try daemon.handleCwd(gpa, client),
                        .Capture => try daemon.handleCapture(gpa, client, &term, msg.payload),
                        .Tail => if (msg.payload.len == 0) {
                            client.wants_output = true;
                        },
                        .Run => try daemon.handleRun(gpa, io, client, msg.payload),
                        .Ack, .AttachAccepted, .TaskComplete, .LabelData, .EnvData, .SessionEnd, .CwdResponse, .WriteSyncAvailable, .Unsupported => {},
                        .Write, .WriteSync => daemon.handleWrite(gpa, client, msg.payload, msg.header.tag == .WriteSync) catch |err| {
                            if (err != error.InputQueueFull and err != error.InvalidPayload) return err;
                            std.log.warn("write rejected: {s}", .{@errorName(err)});
                            _ = daemon.closeClient(gpa, client, i, false);
                            continue :clients_loop;
                        },
                        _ => {
                            std.log.warn(
                                "ignoring unknown IPC tag={d}",
                                .{@backingInt(msg.header.tag)},
                            );
                            ipc.appendMessage(gpa, &client.write_buf, .Unsupported, "") catch {};
                            client.has_pending_output = true;
                        },
                    }
                }
            }

            if (revents & lib_posix.POLL.OUT != 0) {
                // Flush pending output buffers
                const n = lib_posix.write(client.socket_fd, client.pendingOutput()) catch |err| blk: {
                    if (err == error.WouldBlock) break :blk 0;
                    // Error on write, close client
                    const last = daemon.closeClient(gpa, client, i, false);
                    if (last) break :daemon_loop;
                    continue;
                };

                if (n > 0) {
                    client.consumeOutput(n);
                }

                if (client.write_buf.items.len == 0) {
                    client.has_pending_output = false;
                }
            }

            if (revents & (lib_posix.POLL.HUP | lib_posix.POLL.ERR | lib_posix.POLL.NVAL) != 0) {
                // A client that writes and exits (`zmx send`, `zmx run -d`) is
                // reported HUP with part of its message still unread: a pass
                // reads at most 4 KiB. Closing now drops the rest. Leave it to
                // the next pass, which reads on until EOF closes the client.
                if (revents & lib_posix.POLL.IN != 0 and
                    revents & (lib_posix.POLL.ERR | lib_posix.POLL.NVAL) == 0) continue;
                const last = daemon.closeClient(gpa, client, i, false);
                if (last) break :daemon_loop;
            }
        }
    }
}

const ClientResult = struct {
    lost_connection: bool = false,
    kind: enum {
        detach,
        switch_session,
    },
    session_name: ?[]const u8,
    cwd: ?[]const u8 = null,
};

/// Time allowed for a typed leader to reconnect before legacy recovery.
const LEADER_GRACE_MS = 5000;

const AttachmentRole = enum { pending, legacy, watch, interactive, automation };

/// Client represents each terminal that has connected to a session.
///
/// Multiple Clients can connect to a single session.
pub const Client = struct {
    alloc: std.mem.Allocator,
    socket_fd: i32,
    has_pending_output: bool = false,
    role: AttachmentRole = .pending,
    creation_eligible: bool = true,
    attachment_id: u64 = 0,
    revision: u64 = 1,
    applied_claim: u64 = 0,
    claim_ownership_epoch: u64 = 0,
    requested: ipc.Resize = .{ .rows = 24, .cols = 80 },
    requested_pixels: ?ipc.ResizePixels = null,
    /// When this pane last attached or resized; the latest wins an election.
    attention: u64 = 0,
    is_terminal: bool = false, // sent .Init (a `zmx attach`), not a run/send/tail client
    wants_output: bool = false, // subscribed to .Output/.TaskComplete (sent .Init, .Run, or .Tail)
    has_request: bool = false,
    read_buf: ipc.SocketBuffer,
    write_buf: std.ArrayList(u8),
    write_offset: usize = 0,
    replay_remaining: usize = 0,
    history_start: usize = 0,
    history_end: usize = 0,
    env_str: ?[]u8 = null,

    pub fn deinit(self: *Client, gpa: std.mem.Allocator) void {
        lib_posix.close(self.socket_fd);
        self.read_buf.deinit();
        self.write_buf.deinit(self.alloc);
        if (self.env_str) |s| gpa.free(s);
    }

    fn appendHistory(self: *Client, gpa: std.mem.Allocator, tag: ipc.Tag, output: []const u8) !void {
        const start = self.pendingOutput().len;
        try ipc.appendMessage(gpa, &self.write_buf, tag, output);
        // Exempt one solicited response without exempting live bytes
        // queued before it or allowing pipelined requests to grow forever.
        if (self.wants_output and self.history_end == 0 and output.len <= ipc.MAX_PAYLOAD_LEN) {
            self.history_start = start;
            self.history_end = self.pendingOutput().len;
        }
    }

    fn pendingOutput(self: *const Client) []const u8 {
        return self.write_buf.items[self.write_offset..];
    }

    fn consumeOutput(self: *Client, count: usize) void {
        self.replay_remaining -|= count;
        self.history_start -|= count;
        self.history_end -|= count;
        self.write_offset += count;
        if (self.write_offset >= self.pendingOutput().len) {
            self.write_buf.replaceRangeAssumeCapacity(0, self.write_offset, &.{});
            self.write_offset = 0;
        }
    }

    // An initial scrollback snapshot can exceed the live stream budget.
    // Exempt its remaining prefix only until those bytes reach the socket.
    fn overOutputBudget(self: *const Client) bool {
        const history_remaining = self.history_end - self.history_start;
        return self.wants_output and self.pendingOutput().len - self.replay_remaining - history_remaining > 8 * 1024 * 1024;
    }

    fn receivesOutput(self: *const Client, is_managed: bool) bool {
        // Older tail clients never send a request. Keep their stream available,
        // but bound the backlog for undecided clients that do not read.
        return self.wants_output or (!is_managed and !self.has_request and self.pendingOutput().len < 65536);
    }

    fn setEnv(self: *Client, gpa: std.mem.Allocator, env_str: []const u8) !void {
        const replacement = if (env_str.len > 0) try gpa.dupe(u8, env_str) else null;
        if (self.env_str) |s| gpa.free(s);
        self.env_str = replacement;
    }
};

const write_done_marker = "ZMX_WRITE_DONE:";
const write_status_busy = 255;
const write_timeout_ms = 60 * 1000;

/// A `zmx write` waiting on the shell in the session.
const PendingWrite = struct {
    const Id = [32]u8;
    const carry_max = write_done_marker.len + @sizeOf(Id) + 4;

    client: ?*Client,
    id: Id,
    staging_path: []const u8,
    submitted: bool = false,
    deadline_ms: i64,
    // A marker can straddle two PTY reads.
    carry: [carry_max]u8 = undefined,
    carry_len: usize = 0,

    fn deinit(self: PendingWrite, gpa: std.mem.Allocator, io: std.Io) void {
        std.Io.Dir.deleteFileAbsolute(io, self.staging_path) catch |err| {
            std.log.warn("failed to remove staged write: {s}", .{@errorName(err)});
        };
        gpa.free(self.staging_path);
    }
};

/// Daemon is responsible for managing a zmx session.
///
/// It holds all the state for a running session.  Instead of a single daemon for all sessions, we
/// create a daemon for every session.  This has some benefits. The ipc communication between
/// session clients and the daemon doesn't need to be tagged with the session name.  If a daemon
/// crashes for one session won't crash all the other sessions.
///
/// Conceptually it's also much simpler to reason about.
pub const Daemon = struct {
    cfg: *Cfg,
    session_name: []const u8,
    socket_path: []const u8,
    // === opt ===
    operations: std.ArrayList(Operation) = .empty,
    queued_bytes: usize = 0,
    next_attachment_id: u64 = 1,
    next_operation_id: u64 = 1,
    next_attention: u64 = 1,
    io: std.Io,
    /// Set by the loop each iteration so handlers need no clock.
    now_ms: i64 = 0,
    /// A dropped typed leader may reconnect; elect a Mac pane only after this.
    recovery_deadline_ms: ?i64 = null,
    authority_epoch: u64 = 1,
    ownership_epoch: u64 = 1,
    grid: ipc.Resize = .{ .rows = 24, .cols = 80 },
    pending_write: ?PendingWrite = null,
    clients: std.ArrayList(*Client) = .empty,
    labels: std.StringHashMapUnmanaged([]u8) = .empty,
    // This control which client is the leader.  The leader controls terminal state and
    // cols/rows of session.
    leader_client_fd: ?i32 = null,
    creator_pending: bool = false,
    running: bool = true,
    pid: i32 = undefined,
    command: ?[]const []const u8 = null,
    /// The session's working directory in OSC 7 form, `file://<host><path>`.
    /// Kept as a URI rather than a path so `zmx list` shows the host, which is
    /// what tells you a session is inside SSH. Points into `cwd_buf` once set,
    /// so a Daemon must not be copied by value after that.
    cwd: []const u8 = "",
    /// The same directory as a path that can be opened: percent-decoding
    /// applied, scheme and host stripped. Empty when the cwd is on another
    /// host, since then it names no directory here and nothing should chdir
    /// into it. Points into `cwd_path_buf`.
    cwd_path: []const u8 = "",
    cwd_buf: [std.fs.max_path_bytes]u8 = undefined,
    cwd_path_buf: [std.fs.max_path_bytes]u8 = undefined,
    has_pty_output: bool = false,
    created_at: u64, // unix timestamp (ns)
    is_task_mode: bool = false, // flag for when session is run as a task
    task_id: [4]u8 = undefined,
    task_exit_code: ?u8 = null, // null = running or n/a, set when task completes
    task_ended_at: ?u64 = null, // timestamp when task exited
    pty_fd: i32 = -1, // set by daemonLoop so handleRun can probe the foreground process
    shell: []const u8 = "/bin/sh",
    child_reaped: bool = false,
    created_session: bool = false,
    quiet: bool = false,
    watch_verifier: ?managed.WatchVerifier = null,

    /// Create a Daemon. Caller is responsible for freeing all variables passed
    /// into the init fn.
    pub fn init(io: std.Io, cfg: *Cfg, sesh_name: []const u8, socket_path: []const u8) Daemon {
        return .{
            .io = io,
            .cfg = cfg,
            .session_name = sesh_name,
            .socket_path = socket_path,
            .created_at = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
            .task_id = util.generateTaskId(io),
        };
    }

    pub fn deinit(self: *Daemon, gpa: std.mem.Allocator) void {
        self.clients.deinit(gpa);
        var it = self.labels.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            gpa.free(entry.value_ptr.*);
        }
        self.labels.deinit(gpa);
        for (self.operations.items) |op| gpa.free(op.data);
        self.operations.deinit(gpa);
        if (self.pending_write) |pending| pending.deinit(gpa, self.io);
    }

    pub fn shutdown(self: *Daemon, gpa: std.mem.Allocator) void {
        std.log.info("shutting down daemon session={s}", .{self.session_name});
        self.running = false;

        for (self.clients.items) |client| {
            client.deinit(gpa);
            gpa.destroy(client);
        }
        self.clients.clearRetainingCapacity();
    }

    /// Resize the daemon's terminal with prompt_redraw disabled. On resize the
    /// terminal would clear prompt lines expecting the shell to redraw them,
    /// but the shell's redraw goes to the PTY (forwarded to clients), not to
    /// this terminal, so the clearing only corrupts our snapshot state.
    fn resizeTerm(gpa: std.mem.Allocator, term: *ghostty_vt.Terminal, cols: u16, rows: u16) !void {
        const saved = term.flags.shell_redraws_prompt;
        term.flags.shell_redraws_prompt = .false;
        defer term.flags.shell_redraws_prompt = saved;
        try term.resize(gpa, .{ .cols = cols, .rows = rows });
    }

    /// True while a client that sent .Init (a real `zmx attach`) is connected.
    fn hasTerminalClient(self: *const Daemon) bool {
        for (self.clients.items) |c| {
            if (c.is_terminal and c.role != .watch) return true;
        }
        return false;
    }

    pub fn closeClient(self: *Daemon, gpa: std.mem.Allocator, client: *Client, i: usize, shutdown_on_last: bool) bool {
        const fd = client.socket_fd;
        // leader is disconnected, remove ref and let another client claim leader on input
        const was_leader = self.leader_client_fd == client.socket_fd;
        const typed_leader = was_leader and client.role == .interactive;
        if (was_leader) {
            std.log.info(
                "unsetting leader session={s} fd={d}",
                .{ self.session_name, client.socket_fd },
            );
            self.leader_client_fd = null;
            self.ownership_epoch += 1;
            self.authority_epoch += 1;
        }
        self.dropSource(gpa, client.attachment_id);
        if (self.pending_write) |*pending| {
            if (pending.client == client) {
                pending.client = null;
                if (!self.writeCommandStarted()) self.finishWrite(gpa, 1) catch {};
            }
        }
        client.deinit(gpa);
        gpa.destroy(client);
        _ = self.clients.orderedRemove(i);
        if (was_leader) self.broadcastAuthority(gpa) catch {};
        if (typed_leader) {
            // Preserve the grid for a typed reconnect. Read the clock here:
            // earlier work in this iteration may have taken a while.
            self.now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
            self.recovery_deadline_ms = self.now_ms + LEADER_GRACE_MS;
        } else if (self.leader_client_fd == null) {
            self.electRecentTerminal(gpa);
        }
        std.log.info("client disconnected fd={d} remaining={d}", .{ fd, self.clients.items.len });
        if (shutdown_on_last and self.clients.items.len == 0) {
            self.shutdown(gpa);
            return true;
        }
        return false;
    }

    /// ensureSession will either create or re-use the daemon used for a session.
    /// It will spin up a unix socket, double-fork the process (so it survives
    /// the terminal dying), and automatically attach the client to the ipc unix
    /// socket.
    ///
    /// The return bool value indicates if the current process is the daemon
    /// or the client since they have different behaviors post-fork.
    ///
    /// E.g. If it's the client process then we need to connect to the unix socket
    /// and run the clientLoop.  If it's the daemon then we need to bail since
    /// the daemonLoop is created inside this fn and when it returns that means
    /// the daemon stopped and needs to exit.
    pub fn ensureSession(self: *Daemon, io: std.Io, managed_watch_key_file: ?[]const u8) !bool {
        const sesh_name = self.session_name;
        std.log.info("ensure session session={s}", .{sesh_name});
        var dir = try std.Io.Dir.openDirAbsolute(io, self.cfg.socket_dir, .{});
        defer dir.close(io);

        const exists = try socket.sessionExists(io, dir, sesh_name);
        // if daemon is gone then we flip this to true
        var should_create = !exists;

        if (exists) {
            const max_probe_attempts: u8 = 3;
            var probe_attempt: u8 = 0;
            while (true) {
                if (ipc.probeSession(std.heap.c_allocator, self.socket_path)) |probe| {
                    probe.deinit();
                    if (self.command != null) std.log.warn(
                        "session already exists, ignoring command session={s}",
                        .{sesh_name},
                    );
                    break;
                } else |err| {
                    probe_attempt += 1;
                    if (err != error.ConnectionRefused and probe_attempt < max_probe_attempts) {
                        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(150), .real) catch {};
                        continue;
                    }
                    // A slow or incompatible daemon may still own live work.
                    if (err != error.ConnectionRefused) return err;
                    std.log.warn(
                        "session probe failed ({s}, attempts={d}), recreating session={s}",
                        .{ @errorName(err), probe_attempt, sesh_name },
                    );
                    socket.cleanupStaleSocket(io, dir, sesh_name);
                    should_create = true;
                    break;
                }
            }
        }

        if (!should_create) {
            return false;
        }

        if (managed_watch_key_file) |path| self.watch_verifier = try managed.WatchVerifier.load(path);
        return self.run(io, dir, sesh_name);
    }

    pub fn run(self: *Daemon, io: std.Io, dir: std.Io.Dir, sesh_name: []const u8) !bool {
        std.log.info("creating session={s}", .{sesh_name});
        const server_sock_fd: lib_posix.socket_t = try socket.createSocket(self.socket_path);
        const log_fd = if (log.log_system.file) |f| f.handle else -1;

        var keep_fds_open = [_]i32{ server_sock_fd, dir.handle, log_fd };
        const cmd = try daemonize.createCmdZ(self.shell, self.is_task_mode, self.command);

        // `cwd_path` is the decoded path, and is empty when the cwd is on
        // another host: OSC 7 crosses SSH boundaries, so a session that ssh'd
        // elsewhere reports a directory that does not exist on this machine.
        std.log.info("checking pwd={s} path={s}", .{ self.cwd, self.cwd_path });
        if (self.cwd_path.len > 0) {
            const pwd_dir = std.Io.Dir.openDirAbsolute(io, self.cwd_path, .{}) catch |err| blk: {
                std.log.warn("failed to open dir={s} err={s}", .{ self.cwd_path, @errorName(err) });
                break :blk null;
            };
            if (pwd_dir) |pdir| {
                defer std.Io.Dir.close(pdir, io);
                std.log.info("set directory dir={s}", .{self.cwd_path});
                try std.process.setCurrentDir(io, pdir);
            }
        }

        const pty_info = daemonize.daemonize(
            sesh_name,
            cmd,
            &keep_fds_open,
        ) catch |err| {
            switch (err) {
                error.IsClientProc => {
                    self.created_session = true;
                    // send a msg to the client that the session was created.
                    if (!self.quiet) {
                        var w_buf: [2048]u8 = undefined;
                        var w = std.Io.File.stdout().writer(io, &w_buf);
                        try w.interface.print("session \"{s}\" created\n", .{sesh_name});
                        try w.interface.flush();
                    }
                    lib_posix.close(server_sock_fd);
                    return false;
                },
                else => {
                    lib_posix.close(server_sock_fd);
                    dir.deleteFile(io, self.session_name) catch {};
                    return err;
                },
            }
        };
        // =======
        // WARNING: cannot use upstream allocator or io after this point since
        // we forked the process and there's a risk of a mutex (e.g. thread-safe
        // allocator) being locked by a thread prior to fork which can cause a
        // deadlock.
        // =======

        self.pid = pty_info.pid;

        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const new_io = threaded.io();
        self.io = new_io;

        { // re-initialize logs with the session name as the filename
            log.log_system.deinit();
            var log_buf: [4096]u8 = undefined;
            const session_log_name = try std.fmt.bufPrint(
                &log_buf,
                "{s}.log",
                .{sesh_name},
            );
            var fba_buf: [4096]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
            const session_log_path = try std.fs.path.join(
                fba.allocator(),
                &.{ self.cfg.log_dir, session_log_name },
            );
            const log_mode = std.Io.File.Permissions.fromMode(@intCast(self.cfg.log_mode));
            log.log_system.init(new_io, session_log_path, log_mode) catch {};
        }

        const gpa: std.mem.Allocator = blk: {
            if (builtin.mode == .debug) {
                const GPA = std.heap.DebugAllocator(.{});
                const Static = struct {
                    var gpa: GPA = .{};
                };
                break :blk Static.gpa.allocator();
            }
            break :blk std.heap.c_allocator;
        };

        defer {
            // Close and unlink the listen socket BEFORE handleKill()'s
            // 500ms SIGHUP->SIGKILL grace sleep. Otherwise a `zmx run`
            // for the same name issued in that window will hang waiting
            // for a connect.
            lib_posix.close(server_sock_fd);
            std.log.info("deleting socket file session={s}", .{sesh_name});
            dir.deleteFile(new_io, sesh_name) catch |err| {
                std.log.warn("failed to delete socket file err={s}", .{@errorName(err)});
            };
            self.handleKill(gpa, new_io);
            self.deinit(gpa);
            lib_posix.close(pty_info.master_fd);
            if (!self.child_reaped) _ = lib_posix.waitpid(self.pid, 0);
        }

        try daemonLoop(self, gpa, new_io, server_sock_fd, pty_info.master_fd);
        std.log.info("daemon loop shutdown", .{});
        return true;
    }

    const Operation = struct {
        id: u64 = 0,
        after_claim: ?u64 = null,
        kind: enum { automation, user, reply, takeover, resize, recover, file_write } = .automation,
        source: u64 = 0,
        revision: u64 = 0,
        epoch: u64 = 0,
        ownership_epoch: u64 = 0,
        pixels: ?ipc.ResizePixels = null,
        size: ipc.Resize = .{ .rows = 24, .cols = 80 },
        data: []const u8,
        offset: usize = 0,
        started: bool = false,
    };

    fn validSize(size: ipc.Resize) bool {
        return size.rows > 0 and size.cols > 0 and size.rows <= 4096 and size.cols <= 4096;
    }

    fn isManaged(self: *const Daemon) bool {
        return self.watch_verifier != null;
    }

    fn allowsManagedRequest(self: *const Daemon, client: *const Client, tag: ipc.Tag, payload: []const u8) bool {
        const verifier = self.watch_verifier orelse return true;
        return switch (tag) {
            .Init, .Input, .Resize, .ResizePixels, .Detach, .CwdQuery, .Kill, .LabelGet, .LabelSet, .EnvSet => true,
            .Info => !std.mem.eql(u8, payload, ipc.write_capability_query),
            .Authority => client.role == .watch,
            .AttachRole => client.role == .pending and payload.len == 6 + managed.key_len and
                payload[0] == managed.watch_version and payload[1] == 1 and verifier.matches(payload[6..][0..managed.key_len]),
            else => false,
        };
    }

    fn allowed(_: *Daemon, client: *Client, tag: ipc.Tag) bool {
        if (client.role == .watch) return switch (tag) {
            .Authority, .Info, .History, .CwdQuery, .LabelGet, .Detach => true,
            else => false,
        };
        if (client.role == .interactive) return switch (tag) {
            .Authority, .UserBatch, .TerminalReply, .TakeOver, .RequestedSize, .Downgrade, .Info, .History, .CwdQuery, .LabelGet, .Detach => true,
            else => false,
        };
        if (client.role == .automation and tag == .AttachRole) return false;
        return tag != .UserBatch and tag != .TerminalReply and tag != .TakeOver and tag != .RequestedSize and tag != .Downgrade;
    }

    fn authority(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        var bytes: [20]u8 = undefined;
        const leader = self.getLeaderClient();
        std.mem.writeInt(u64, bytes[0..8], if (leader) |c| c.attachment_id else 0, .little);
        std.mem.writeInt(u64, bytes[8..16], self.authority_epoch, .little);
        std.mem.writeInt(u16, bytes[16..18], self.grid.rows, .little);
        std.mem.writeInt(u16, bytes[18..20], self.grid.cols, .little);
        try ipc.appendMessage(gpa, &client.write_buf, .Authority, &bytes);
        client.has_pending_output = true;
    }

    fn broadcastAuthority(self: *Daemon, gpa: std.mem.Allocator) !void {
        for (self.clients.items) |c| {
            if (c.role == .watch or c.role == .interactive) try self.authority(gpa, c);
        }
    }

    fn handleTyped(self: *Daemon, gpa: std.mem.Allocator, client: *Client, term: *ghostty_vt.Terminal, tag: ipc.Tag, payload: []const u8) !void {
        if (tag == .Authority) {
            if (payload.len == 0) try self.authority(gpa, client);
            return;
        }
        if (tag == .AttachRole) {
            if (client.role != .pending) return;
            if (payload.len < 6) return;
            if (!self.isManaged() and (payload.len != 6 or payload[0] != 1)) return;
            if (payload[1] != 1 and payload[1] != 2) return;
            const size = ipc.Resize{ .rows = std.mem.readInt(u16, payload[2..4], .little), .cols = std.mem.readInt(u16, payload[4..6], .little) };
            if (!validSize(size)) return;
            if (payload[1] == 2) try self.reserveCreationResize(gpa, client);
            client.role = if (payload[1] == 1) .watch else .interactive;
            client.wants_output = true;
            client.requested = size;
            var accepted: [16]u8 = undefined;
            std.mem.writeInt(u64, accepted[0..8], client.attachment_id, .little);
            std.mem.writeInt(u64, accepted[8..16], client.revision, .little);
            try ipc.appendMessage(gpa, &client.write_buf, .AttachAccepted, &accepted);
            if (client.role == .interactive) try self.claimCreation(gpa, client);
            try self.authority(gpa, client);
            if (util.serializeTerminalState(gpa, term, client.requested.rows, client.requested.cols)) |snapshot| {
                defer gpa.free(snapshot);
                try ipc.appendMessage(gpa, &client.write_buf, .Output, snapshot);
                client.replay_remaining = client.pendingOutput().len;
            }
            return;
        }
        if (payload.len < 16 or client.role != .interactive) return;
        if (std.mem.readInt(u64, payload[0..8], .little) != client.attachment_id or std.mem.readInt(u64, payload[8..16], .little) != client.revision) return;
        if (tag == .Downgrade) {
            if (payload.len != 16) return;
            client.role = .watch;
            client.revision += 1;
            self.dropSource(gpa, client.attachment_id);
            const was_leader = self.leader_client_fd == client.socket_fd;
            if (was_leader) {
                self.leader_client_fd = null;
                self.ownership_epoch += 1;
                self.authority_epoch += 1;
            }
            try self.broadcastAuthority(gpa);
            if (was_leader) self.electRecentTerminal(gpa);
            return;
        }
        if (tag == .TerminalReply) {
            if (payload.len <= 24 or self.leader_client_fd != client.socket_fd) return;
            const epoch = std.mem.readInt(u64, payload[16..24], .little);
            if (epoch != self.authority_epoch) return;
            try self.queueOperation(gpa, .{ .kind = .reply, .source = client.attachment_id, .revision = client.revision, .epoch = epoch, .data = payload[24..] });
            return;
        }
        if (payload.len < 20) return;
        const size = ipc.Resize{ .rows = std.mem.readInt(u16, payload[16..18], .little), .cols = std.mem.readInt(u16, payload[18..20], .little) };
        if (!validSize(size)) return;
        if (tag != .UserBatch and payload.len != 20) return;
        if (tag == .UserBatch and payload.len == 20) return;
        client.requested = size;
        if (tag == .RequestedSize) {
            try self.queueResize(gpa, client);
            return;
        }
        try self.queueOperation(gpa, .{ .kind = if (tag == .UserBatch) .user else if (tag == .TakeOver) .takeover else .resize, .source = client.attachment_id, .revision = client.revision, .epoch = self.authority_epoch, .ownership_epoch = self.ownership_epoch, .pixels = client.requested_pixels, .size = size, .data = if (tag == .UserBatch) payload[20..] else "" });
    }

    fn queueOperation(self: *Daemon, gpa: std.mem.Allocator, value: Operation) !void {
        try self.queueOperationLimit(gpa, value, PTY_WRITE_BUF_MAX);
        if ((value.kind == .user or value.kind == .takeover) and
            self.pending_write != null and !self.writeCommandStarted())
        {
            try self.finishWrite(gpa, 1);
        }
    }

    fn queueOperationLimit(self: *Daemon, gpa: std.mem.Allocator, value: Operation, limit: usize) !void {
        if (self.queued_bytes + value.data.len > limit or self.operations.items.len >= 4096) return error.InputQueueFull;
        try self.operations.ensureUnusedCapacity(gpa, 1);
        var op = value;
        op.data = try gpa.dupe(u8, value.data);
        op.id = self.next_operation_id;
        self.next_operation_id += 1;
        var index = self.operations.items.len;
        if (self.pending_write != null and !self.pending_write.?.submitted and
            (op.kind == .resize or op.kind == .recover or op.kind == .reply))
        {
            // Keep terminal control responsive while a write waits for its shell.
            for (self.operations.items, 0..) |queued, i| {
                if (queued.kind == .file_write and queued.offset == 0) {
                    index = i;
                    break;
                }
            }
        }
        self.operations.insertAssumeCapacity(index, op);
        self.queued_bytes += op.data.len;
    }

    fn queueResize(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        var after_claim: ?u64 = null;
        var i = self.operations.items.len;
        while (i > 0) {
            i -= 1;
            const op = self.operations.items[i];
            if (op.source == client.attachment_id and op.revision == client.revision and
                (op.kind == .user or op.kind == .takeover or op.kind == .recover) and !op.started)
            {
                after_claim = op.id;
                break;
            }
        }
        if (after_claim == null and self.leader_client_fd == null and recoversLeadership(client)) {
            // Checked again at flush: an earlier queued claim wins.
            try self.queueOperation(gpa, .{ .kind = .recover, .source = client.attachment_id, .revision = client.revision, .pixels = client.requested_pixels, .size = client.requested, .data = "" });
            return;
        }
        if (after_claim == null and self.leader_client_fd != client.socket_fd) return;
        try self.queueOperation(gpa, .{ .kind = .resize, .source = client.attachment_id, .revision = client.revision, .ownership_epoch = self.ownership_epoch, .after_claim = after_claim, .pixels = client.requested_pixels, .size = client.requested, .data = "" });
    }

    fn noteAttention(self: *Daemon, client: *Client) void {
        client.attention = self.next_attention;
        self.next_attention += 1;
    }

    /// Runs the election once a dropped typed leader's grace period ends.
    fn expireRecoveryGrace(self: *Daemon, gpa: std.mem.Allocator) void {
        const deadline = self.recovery_deadline_ms orelse return;
        if (self.now_ms < deadline) return;
        self.recovery_deadline_ms = null;
        if (self.leader_client_fd == null) self.electRecentTerminal(gpa);
    }

    /// A Mac terminal pane (legacy attach) may lead a leaderless session
    /// without typing. Typed relays, watchers and automation must claim.
    fn recoversLeadership(client: *const Client) bool {
        return client.role == .legacy and client.is_terminal and client.creation_eligible;
    }

    /// In a leaderless session, the Mac pane that most recently attached or
    /// resized leads at its own size. Focus reaches here as a resize.
    fn electRecentTerminal(self: *Daemon, gpa: std.mem.Allocator) void {
        if (self.recovery_deadline_ms != null) return;
        var recent: ?*Client = null;
        for (self.clients.items) |c| {
            if (!recoversLeadership(c)) continue;
            if (recent == null or c.attention > recent.?.attention) recent = c;
        }
        const c = recent orelse return;
        // A stalled queue must not grow by one resize per departure.
        for (self.operations.items) |op| {
            if (op.kind == .recover and op.source == c.attachment_id) return;
        }
        self.queueResize(gpa, c) catch |err| {
            std.log.warn("leadership recovery not queued: {s}", .{@errorName(err)});
        };
    }

    fn removeOperation(self: *Daemon, gpa: std.mem.Allocator, index: usize) void {
        const op = self.operations.orderedRemove(index);
        self.queued_bytes -= op.data.len;
        gpa.free(op.data);
    }

    fn dropSource(self: *Daemon, gpa: std.mem.Allocator, source: u64) void {
        var i = self.operations.items.len;
        while (i > 0) {
            i -= 1;
            if (self.operations.items[i].source == source) self.removeOperation(gpa, i);
        }
    }

    fn writeCommandStarted(self: *const Daemon) bool {
        if (self.pending_write.?.submitted) return true;
        if (self.operations.items.len == 0) return false;
        const op = self.operations.items[0];
        return op.kind == .file_write and op.offset != 0;
    }

    fn canSubmitWrite(self: *const Daemon, fd: i32, term: *const ghostty_vt.Terminal) bool {
        // A foreground job or alternate-screen app may leave the helper unread.
        return term.screens.active_key == .primary and cross.tcgetpgrp(fd) == self.pid;
    }

    fn hasWritableOperations(self: *const Daemon, fd: i32, term: *const ghostty_vt.Terminal) bool {
        if (self.operations.items.len == 0) return false;
        const op = self.operations.items[0];
        return op.kind != .file_write or op.offset != 0 or self.canSubmitWrite(fd, term);
    }

    fn flushOperations(self: *Daemon, gpa: std.mem.Allocator, fd: i32, term: *ghostty_vt.Terminal) !void {
        while (self.operations.items.len > 0) {
            const op = &self.operations.items[0];
            if (op.kind == .file_write and op.offset == 0 and !self.canSubmitWrite(fd, term)) return;
            var source: ?*Client = null;
            for (self.clients.items) |c| {
                if (c.attachment_id == op.source and c.revision == op.revision and c.role != .watch) source = c;
            }
            const resize_valid = if (source) |c| self.leader_client_fd == c.socket_fd and
                (if (op.after_claim) |claim| c.applied_claim == claim and c.claim_ownership_epoch == self.ownership_epoch else op.ownership_epoch == self.ownership_epoch) else false;
            if ((op.source != 0 and source == null) or (op.kind == .reply and op.epoch != self.authority_epoch) or (op.kind == .resize and !resize_valid) or (op.kind == .recover and self.leader_client_fd != null)) {
                self.removeOperation(gpa, 0);
                continue;
            }
            if (!op.started) {
                if (op.kind == .user or op.kind == .takeover or op.kind == .resize or op.kind == .recover) {
                    var ws: cross.struct_winsize = undefined;
                    if (cross.ioctl(fd, cross.TIOCGWINSZ, &ws) != 0) {
                        self.removeOperation(gpa, 0);
                        continue;
                    }
                    ws.ws_row = op.size.rows;
                    ws.ws_col = op.size.cols;
                    if (op.pixels) |pixels| {
                        ws.ws_xpixel = pixels.xpixel;
                        ws.ws_ypixel = pixels.ypixel;
                    }
                    if (cross.ioctl(fd, cross.TIOCSWINSZ, &ws) != 0) {
                        self.removeOperation(gpa, 0);
                        continue;
                    }
                    try resizeTerm(gpa, term, op.size.cols, op.size.rows);
                    const grid_changed = self.grid.rows != op.size.rows or self.grid.cols != op.size.cols;
                    self.grid = op.size;
                    if (op.kind != .resize and (op.kind == .takeover or self.leader_client_fd != source.?.socket_fd)) {
                        try self.setLeader(gpa, source.?);
                    } else if (grid_changed) {
                        try self.broadcastAuthority(gpa);
                    }
                    if (op.kind == .user or op.kind == .takeover or op.kind == .recover) {
                        // A following resize belongs to this ordered claim, not its receipt-time leader.
                        source.?.applied_claim = op.id;
                        source.?.claim_ownership_epoch = self.ownership_epoch;
                    }
                }
                op.started = true;
            }
            if (op.offset < op.data.len) {
                const n = lib_posix.write(fd, op.data[op.offset..]) catch |err| {
                    if (err == error.WouldBlock) return;
                    if (op.kind == .file_write) {
                        try self.finishWrite(gpa, 1);
                        continue;
                    }
                    self.removeOperation(gpa, 0);
                    continue;
                };
                if (n == 0) return;
                op.offset += n;
                if (op.offset < op.data.len) return;
            }
            if (op.kind == .file_write) {
                const pending = &self.pending_write.?;
                pending.submitted = true;
                pending.deadline_ms = self.now_ms + write_timeout_ms;
            }
            self.removeOperation(gpa, 0);
        }
    }

    fn reserveCreationResize(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        if (!self.creator_pending or !client.creation_eligible) return;
        // Reject before accepting the handshake or consuming creation. The
        // empty resize needs an operation slot, but no payload capacity.
        if (self.operations.items.len >= 4096) return error.InputQueueFull;
        try self.operations.ensureUnusedCapacity(gpa, 1);
    }

    fn claimCreation(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        if (!self.creator_pending or !client.creation_eligible) return;
        self.creator_pending = false;
        // ponytail: creation belongs to the first valid terminal handshake on
        // this fresh daemon. Watch and automation never consume that right.
        try self.setLeader(gpa, client);
        try self.queueResize(gpa, client);
    }

    fn setLeader(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        std.log.info("setting new leader client_fd={d}", .{client.socket_fd});
        self.recovery_deadline_ms = null;
        if (self.leader_client_fd != client.socket_fd) self.ownership_epoch += 1;
        self.leader_client_fd = client.socket_fd;
        self.authority_epoch += 1;
        try self.broadcastAuthority(gpa);
    }

    fn getLeaderClient(self: *Daemon) ?*Client {
        for (self.clients.items) |client| {
            if (self.leader_client_fd == client.socket_fd) {
                return client;
            }
        }
        return null;
    }

    const PTY_WRITE_BUF_MAX = 256 * 1024;

    /// Queue bytes for the PTY's stdin. Flushed by daemonLoop on POLLOUT.
    /// Automation has no attachment authority. Reject new payloads at the cap;
    /// never evict a partially forwarded batch to make room.
    fn queuePtyInput(self: *Daemon, gpa: std.mem.Allocator, data: []const u8) void {
        if (data.len == 0) return;
        self.queueOperation(gpa, .{ .data = data }) catch |err| {
            std.log.warn("pty input rejected: {s}", .{@errorName(err)});
        };
    }

    fn broadcastSessionEnd(self: *Daemon, gpa: std.mem.Allocator, polls: *std.ArrayList(lib_posix.pollfd), reason: ipc.SessionEndReason, code: i32) void {
        // Never inject SessionEnd in the middle of a partially written frame.
        // Share one shutdown deadline across all readers, including stalled ones.
        const payload = ipc.SessionEnd.init(reason, code);
        const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + 500;
        polls.clearRetainingCapacity();
        for (self.clients.items) |client| {
            ipc.appendMessage(gpa, &client.write_buf, .SessionEnd, std.mem.asBytes(&payload)) catch return;
            polls.append(gpa, .{ .fd = client.socket_fd, .events = lib_posix.POLL.OUT, .revents = 0 }) catch return;
        }
        var active = polls.items.len;
        while (active > 0) {
            const remaining = deadline - std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (remaining <= 0 or (lib_posix.poll(polls.items, @intCast(remaining)) catch return) == 0) return;
            for (polls.items, self.clients.items) |*entry, client| {
                if (entry.revents == 0 or entry.fd < 0) continue;
                if (entry.revents & lib_posix.POLL.OUT != 0) {
                    const n = lib_posix.write(entry.fd, client.pendingOutput()) catch |err| blk: {
                        if (err == error.WouldBlock) continue;
                        break :blk 0;
                    };
                    client.consumeOutput(n);
                    if (n > 0 and client.pendingOutput().len > 0) continue;
                }
                entry.fd = -1;
                active -= 1;
            }
        }
    }

    pub fn handleInput(
        self: *Daemon,
        gpa: std.mem.Allocator,
        client: *Client,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        if (client.role != .legacy) return;
        if (term.flags.mouse_event == .none and util.isMouseReport(payload)) return;
        if (util.isUserInput(payload)) {
            try self.queueOperation(gpa, .{ .kind = .user, .source = client.attachment_id, .revision = client.revision, .pixels = client.requested_pixels, .size = client.requested, .data = payload });
        } else if (self.leader_client_fd == client.socket_fd) {
            try self.queueOperation(gpa, .{ .kind = .reply, .source = client.attachment_id, .revision = client.revision, .epoch = self.authority_epoch, .data = payload });
        }
    }

    /// Queue input from `zmx send` without changing interactive client leadership.
    pub fn handleSend(self: *Daemon, gpa: std.mem.Allocator, payload: []const u8) void {
        self.queuePtyInput(gpa, payload);
    }

    pub fn handleSwitch(self: *Daemon, gpa: std.mem.Allocator, session_name: []const u8) !void {
        for (self.clients.items) |client| {
            if (self.leader_client_fd == client.socket_fd) {
                // Include the daemon's current cwd so the new session can start
                // in the right directory. A remote cwd is left out: it names no
                // directory here, so the new session is better off with the
                // attaching client's own cwd than with a path it cannot enter.
                if (self.cwd.len > 0 and self.cwd_path.len > 0) {
                    var payload = gpa.alloc(u8, session_name.len + 1 + self.cwd.len) catch return;
                    defer gpa.free(payload);
                    @memcpy(payload[0..session_name.len], session_name);
                    payload[session_name.len] = '\n';
                    @memcpy(payload[session_name.len + 1 ..], self.cwd);
                    ipc.appendMessage(gpa, &client.write_buf, .Switch, payload) catch |err| {
                        std.log.warn(
                            "failed to buffer terminal state for client err={s}",
                            .{@errorName(err)},
                        );
                    };
                } else {
                    ipc.appendMessage(gpa, &client.write_buf, .Switch, session_name) catch |err| {
                        std.log.warn(
                            "failed to buffer terminal state for client err={s}",
                            .{@errorName(err)},
                        );
                    };
                }
                client.has_pending_output = true;
                return;
            }
        }
    }

    pub fn handleInit(
        self: *Daemon,
        gpa: std.mem.Allocator,
        client: *Client,
        pty_fd: i32,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        if (payload.len != @sizeOf(ipc.Resize)) return;

        const resize = std.mem.bytesToValue(ipc.Resize, payload);
        if (!validSize(resize)) return;
        try self.reserveCreationResize(gpa, client);
        const initial_attach = !client.wants_output;
        client.role = .legacy;
        client.is_terminal = true;
        client.wants_output = true;
        client.requested = resize;
        self.noteAttention(client);
        try self.claimCreation(gpa, client);
        if (self.leader_client_fd == null) self.queueResize(gpa, client) catch |err| {
            // Reattach still succeeds; the pane's next resize retries.
            if (err != error.InputQueueFull) return err;
        };

        if (self.has_pty_output) {
            const cursor = &term.screens.active.cursor;
            std.log.debug(
                "cursor before serialize: x={d} y={d} pending_wrap={}",
                .{ cursor.x, cursor.y, cursor.pending_wrap },
            );
            // Apply a queued recovery first so the snapshot is laid out at
            // the grid this pane will see, not the previous leader's.
            try self.flushOperations(gpa, pty_fd, term);
            if (util.serializeTerminalState(gpa, term, client.requested.rows, client.requested.cols)) |term_output| {
                std.log.debug("serialize terminal state", .{});
                defer gpa.free(term_output);
                ipc.appendMessage(gpa, &client.write_buf, .Output, term_output) catch |err| {
                    std.log.warn(
                        "failed to buffer terminal state for client err={s}",
                        .{@errorName(err)},
                    );
                };
                if (initial_attach) client.replay_remaining = client.pendingOutput().len;
                client.has_pending_output = true;
            }
        }
    }

    pub fn handleResize(
        self: *Daemon,
        gpa: std.mem.Allocator,
        client: *Client,
        pty_fd: i32,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        _ = pty_fd;
        _ = term;
        if (payload.len != @sizeOf(ipc.Resize)) return;
        const size = std.mem.bytesToValue(ipc.Resize, payload);
        if (!validSize(size)) return;
        client.requested = size;
        self.noteAttention(client);
        try self.queueResize(gpa, client);
    }

    pub fn handleResizePixels(self: *Daemon, gpa: std.mem.Allocator, client: *Client, payload: []const u8) !void {
        if (payload.len != @sizeOf(ipc.ResizePixels)) return;
        const pixels = std.mem.bytesToValue(ipc.ResizePixels, payload);
        client.requested_pixels = pixels;
        self.noteAttention(client);
        try self.queueResize(gpa, client);
    }

    pub fn handleDetach(self: *Daemon, gpa: std.mem.Allocator, client: *Client, i: usize) void {
        std.log.info("client detach session={s} fd={d}", .{ self.session_name, client.socket_fd });
        const payload = ipc.SessionEnd.init(.detached, 0);
        ipc.send(client.socket_fd, .SessionEnd, std.mem.asBytes(&payload)) catch {};
        _ = self.closeClient(gpa, client, i, false);
    }

    pub fn handleDetachAll(self: *Daemon, gpa: std.mem.Allocator) void {
        std.log.info("detach all clients={d}", .{self.clients.items.len});
        while (self.clients.items.len > 0) {
            const last = self.clients.items.len - 1;
            const client_to_close = self.clients.items[last];
            const payload = ipc.SessionEnd.init(.detached, 0);
            ipc.send(client_to_close.socket_fd, .SessionEnd, std.mem.asBytes(&payload)) catch {};
            _ = self.closeClient(gpa, client_to_close, last, false);
        }
    }

    pub fn handleKill(self: *Daemon, gpa: std.mem.Allocator, io: std.Io) void {
        std.log.info("kill received session={s}", .{self.session_name});
        self.shutdown(gpa);
        // gracefully shutdown shell processes, shells tend to ignore SIGTERM so we send SIGHUP
        // instead
        //   https://www.gnu.org/software/bash/manual/html_node/Signals.html
        // negative pid means kill process and children
        std.log.info("sending SIGHUP session={s} pid={d}", .{ self.session_name, self.pid });
        lib_posix.kill(-self.pid, lib_posix.SIG.HUP) catch |err| {
            std.log.warn("failed to send SIGHUP to pty child err={s}", .{@errorName(err)});
        };
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(500), .real) catch unreachable;
        lib_posix.kill(-self.pid, lib_posix.SIG.KILL) catch |err| {
            std.log.warn("failed to send SIGKILL to pty child err={s}", .{@errorName(err)});
        };
    }

    pub fn handleInfo(self: *Daemon, gpa: std.mem.Allocator, client: *Client, term: *ghostty_vt.Terminal) !void {
        self.setPwd(term);

        // zeroes() so asBytes() doesn't ship struct padding + unused cmd/cwd
        // tail bytes (daemon stack contents) to clients.
        var info = std.mem.zeroes(ipc.Info);
        info.clients_len = self.clients.items.len - 1;
        info.pid = self.pid;
        info.created_at = self.created_at;
        info.task_ended_at = self.task_ended_at orelse 0;
        info.task_exit_code = self.task_exit_code orelse 0;
        info.managed = @intFromBool(self.isManaged());
        info.daemon_pid = @intCast(std.c.getpid());

        // Build command string from args, re-quoting args that contain
        // shell-special characters so the displayed command is copy-pasteable.
        const cur_cmd = self.command;
        if (cur_cmd) |args| {
            for (args, 0..) |arg, i| {
                const quoted = if (util.shellNeedsQuoting(arg))
                    util.shellQuote(gpa, arg) catch null
                else
                    null;
                defer if (quoted) |q| gpa.free(q);
                const src = quoted orelse arg;

                const need = src.len + @as(usize, if (i > 0) 1 else 0);
                if (info.cmd_len + need > ipc.MAX_CMD_LEN) {
                    const ellipsis = "...";
                    if (info.cmd_len + ellipsis.len <= ipc.MAX_CMD_LEN) {
                        @memcpy(info.cmd[info.cmd_len..][0..ellipsis.len], ellipsis);
                        info.cmd_len += ellipsis.len;
                    }
                    break;
                }

                if (i > 0) {
                    info.cmd[info.cmd_len] = ' ';
                    info.cmd_len += 1;
                }
                @memcpy(info.cmd[info.cmd_len..][0..src.len], src);
                info.cmd_len += @intCast(src.len);
            }
        }

        info.cwd_len = @intCast(@min(self.cwd.len, ipc.MAX_CWD_LEN));
        @memcpy(info.cwd[0..info.cwd_len], self.cwd[0..info.cwd_len]);

        try ipc.appendMessage(gpa, &client.write_buf, .Info, std.mem.asBytes(&info));
        client.has_pending_output = true;
    }

    pub fn handleHistory(
        self: *Daemon,
        gpa: std.mem.Allocator,
        client: *Client,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        if (payload.len > 1) return;
        const format: util.HistoryFormat = if (payload.len == 0)
            .plain
        else
            std.enums.fromInt(util.HistoryFormat, payload[0]) orelse return;
        self.setPwd(term);
        if (util.serializeTerminal(gpa, term, format)) |output| {
            defer gpa.free(output);
            try client.appendHistory(gpa, .History, output);
            client.has_pending_output = true;
        } else {
            try ipc.appendMessage(gpa, &client.write_buf, .History, "");
            client.has_pending_output = true;
        }
    }

    pub fn handleCwd(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        const resolved = cwd_mod.cwdForSession(gpa, self.pty_fd, self.pid) catch null;
        defer if (resolved) |path| gpa.free(path);
        const response = if (resolved) |path| ipc.CwdResponse.fromPath(path) else ipc.CwdResponse.empty();
        try ipc.appendMessage(gpa, &client.write_buf, .CwdResponse, std.mem.asBytes(&response));
        client.has_pending_output = true;
    }

    pub fn handleCapture(
        self: *Daemon,
        gpa: std.mem.Allocator,
        client: *Client,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        if (payload.len != @sizeOf(ipc.Capture)) return;
        const request = std.mem.bytesToValue(ipc.Capture, payload);
        const format = std.enums.fromInt(util.HistoryFormat, request.format) orelse return;
        self.setPwd(term);
        const output = util.serializeTerminalRange(gpa, term, format, request.rows);
        defer if (output) |text| gpa.free(text);
        try client.appendHistory(gpa, .Capture, output orelse "");
        client.has_pending_output = true;
    }

    pub fn handleRun(self: *Daemon, gpa: std.mem.Allocator, io: std.Io, client: *Client, payload: []const u8) !void {
        // Reset task tracking so the new command's exit marker is detected.
        // Without this, a second `zmx run` on the same session is ignored
        // because task_exit_code is still set from the first run.
        self.task_exit_code = null;
        self.task_ended_at = null;
        self.is_task_mode = true;
        self.creator_pending = false;
        self.task_id = util.generateTaskId(io);

        if (payload.len == 0) return;

        client.wants_output = true;
        const cmd = payload;

        // Chain the exit marker with `;` on the same line. `$?` captures the
        // exit code of the command (not the `;`). The sole exception is when
        // the command contains a heredoc (`<<`), the delimiter must be alone
        // on its line, so the marker goes on the next line instead.
        var buf: [1024]u8 = undefined;
        const marker = try util.getTaskExitMarker(&buf, self.task_id);
        var single_buf: [1024]u8 = undefined;
        const single_line_marker = try std.fmt.bufPrint(&single_buf, "; echo {s}$?\r", .{marker});
        var here_buf: [1024]u8 = undefined;
        const heredoc_marker = try std.fmt.bufPrint(&here_buf, "\r\necho {s}$?\r", .{marker});
        const uses_heredoc = std.mem.indexOf(u8, cmd, "<<") != null;

        if (cmd.len > 0 and cmd[cmd.len - 1] == '\r') {
            self.queuePtyInput(gpa, cmd[0 .. cmd.len - 1]);
        } else {
            self.queuePtyInput(gpa, cmd);
        }
        self.queuePtyInput(gpa, if (uses_heredoc) heredoc_marker else single_line_marker);

        try ipc.appendMessage(gpa, &client.write_buf, .Ack, "");
        client.has_pending_output = true;
        std.log.debug("run command len={d}", .{payload.len});
    }

    /// Store the session's working directory as a plain path.
    ///
    /// Accepts either an OSC 7 value (`file://<host><path>`, percent-encoded)
    /// or a path. Decoding here rather than at each use keeps `zmx list`
    /// printing a path and lets the chdir on session create find directories
    /// whose names needed escaping.
    ///
    /// The value is copied, so callers may pass a temporary.
    pub fn setCwd(self: *Daemon, value: []const u8) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
        const hostname = std.posix.gethostname(&host_buf) catch "";
        const cwd = util.parseOsc7Cwd(&buf, value, hostname) orelse {
            std.log.warn("ignoring unusable cwd={s}", .{value});
            return;
        };

        // Store the URI form. A caller that handed us a plain path gets one
        // built here, so `cwd` has the same shape no matter the source. A value
        // that already was a URI is kept verbatim, so `list` shows what the
        // shell actually reported.
        self.cwd = if (std.fs.path.isAbsolute(value))
            util.toOsc7Cwd(&self.cwd_buf, value, hostname) orelse return
        else blk: {
            if (value.len > self.cwd_buf.len) return;
            @memcpy(self.cwd_buf[0..value.len], value);
            break :blk self.cwd_buf[0..value.len];
        };

        // Only keep an openable path when it names a directory on this host.
        if (cwd.is_local and cwd.path.len <= self.cwd_path_buf.len) {
            @memcpy(self.cwd_path_buf[0..cwd.path.len], cwd.path);
            self.cwd_path = self.cwd_path_buf[0..cwd.path.len];
        } else {
            self.cwd_path = "";
        }
        std.log.info("set cwd={s} path={s}", .{ self.cwd, self.cwd_path });
    }

    fn setPwd(self: *Daemon, term: *ghostty_vt.Terminal) void {
        const pwd = term.getPwd() orelse return;
        if (std.mem.eql(u8, self.cwd, pwd)) return;
        self.setCwd(pwd);
    }

    pub fn handleOutput(self: *Daemon, gpa: std.mem.Allocator, payload: []const u8, term: *ghostty_vt.Terminal, vt_stream: anytype) !void {
        vt_stream.nextSlice(payload);
        self.setPwd(term);
        self.has_pty_output = true;
        for (self.clients.items) |client| {
            if (!client.receivesOutput(self.isManaged())) continue;
            try ipc.appendMessage(gpa, &client.write_buf, .Output, payload);
            client.has_pending_output = true;
        }
        if (self.clients.items.len > 0) {
            lib_posix.kill(self.pid, lib_posix.SIG.WINCH) catch |err| {
                std.log.warn("failed to send SIGWINCH err={s}", .{@errorName(err)});
            };
        }
    }

    fn handleWrite(self: *Daemon, gpa: std.mem.Allocator, client: *Client, payload: []const u8, synchronous: bool) !void {
        // Wire format: [u32 path len][path bytes][file content]
        if (payload.len < @sizeOf(u32)) return error.InvalidPayload;
        const path_len = std.mem.bytesToValue(u32, payload[0..@sizeOf(u32)]);
        const data = payload[@sizeOf(u32)..];
        if (path_len > data.len) return error.InvalidPayload;
        const file_path = data[0..path_len];
        const file_content = data[path_len..];

        if (!synchronous and self.queued_bytes > PTY_WRITE_BUF_MAX) return error.InputQueueFull;
        if (synchronous and self.pending_write != null) {
            try ipc.appendMessage(gpa, &client.write_buf, .Ack, &[_]u8{write_status_busy});
            client.has_pending_output = true;
            return;
        }

        const path = try util.shellQuote(gpa, file_path);
        defer gpa.free(path);

        var command: std.Io.Writer.Allocating = .init(gpa);
        defer command.deinit();
        if (!synchronous) {
            // Write was published as an ordered, fire-and-forget request.
            const encoded = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(file_content.len));
            defer gpa.free(encoded);
            _ = std.base64.standard.Encoder.encode(encoded, file_content);
            try command.writer.print("printf '%s' '{s}' | base64 -d > {s}\r", .{ encoded, path });
            const bytes = command.written();
            try self.queueOperationLimit(gpa, .{ .data = bytes }, PTY_WRITE_BUF_MAX + bytes.len);
            try ipc.appendMessage(gpa, &client.write_buf, .Ack, "");
            client.has_pending_output = true;
            return;
        }

        const pending = self.stageWrite(gpa, client, file_content) catch |err| {
            std.log.warn("could not stage file write: {s}", .{@errorName(err)});
            try ipc.appendMessage(gpa, &client.write_buf, .Ack, &[_]u8{1});
            client.has_pending_output = true;
            return;
        };
        errdefer pending.deinit(gpa, self.io);
        const staging_path = try util.shellQuote(gpa, pending.staging_path);
        defer gpa.free(staging_path);
        // Open the staged input first. An expired command with a missing
        // staging file must leave the destination untouched.
        try command.writer.print(
            "sh -c 'cat <\"$1\" >\"$2\";printf \"\\nZMX_WR\"\"ITE_DONE:%s:%s\\n\" \"$3\" \"$?\"' sh {s} {s} {s}\r",
            .{ staging_path, path, pending.id },
        );
        self.queueOperation(gpa, .{ .kind = .file_write, .data = command.written() }) catch |err| {
            if (err != error.InputQueueFull) return err;
            try ipc.appendMessage(gpa, &client.write_buf, .Ack, &[_]u8{1});
            client.has_pending_output = true;
            pending.deinit(gpa, self.io);
            return;
        };
        self.pending_write = pending;
        std.log.debug(
            "write command len={d} file_path={s}",
            .{ file_content.len, file_path },
        );
    }

    fn stageWrite(self: *Daemon, gpa: std.mem.Allocator, client: *Client, content: []const u8) !PendingWrite {
        var unique: [16]u8 = undefined;
        try self.io.randomSecure(&unique);
        const id = std.fmt.bytesToHex(unique, .lower);
        const staging_path = try std.fmt.allocPrint(gpa, "{s}/.zmx-write-{s}", .{ self.cfg.socket_dir, id });
        errdefer gpa.free(staging_path);

        const file = try std.Io.Dir.createFileAbsolute(self.io, staging_path, .{
            .exclusive = true,
            .permissions = .fromMode(0o600),
        });
        errdefer std.Io.Dir.deleteFileAbsolute(self.io, staging_path) catch {};
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, content);
        return .{ .client = client, .id = id, .staging_path = staging_path, .deadline_ms = self.now_ms + write_timeout_ms };
    }

    fn finishWrite(self: *Daemon, gpa: std.mem.Allocator, exit_status: u8) !void {
        const pending = self.pending_write.?;
        self.pending_write = null;
        pending.deinit(gpa, self.io);

        for (self.operations.items, 0..) |*op, i| {
            if (op.kind != .file_write) continue;
            // Finish sending any partial command so its trailing bytes do
            // not become part of the next input line.
            if (op.offset == 0) self.removeOperation(gpa, i) else op.kind = .automation;
            break;
        }

        if (pending.client) |c| {
            try ipc.appendMessage(gpa, &c.write_buf, .Ack, &[_]u8{exit_status});
            c.has_pending_output = true;
        }
    }

    fn checkWriteDeadline(self: *Daemon, gpa: std.mem.Allocator, now_ms: i64) !void {
        if (now_ms >= self.pending_write.?.deadline_ms) try self.finishWrite(gpa, 1);
    }

    /// Acknowledge only the completion marker for this submitted write.
    fn scanWriteMarkers(self: *Daemon, gpa: std.mem.Allocator, data: []const u8) !void {
        const pending = if (self.pending_write) |*p| p else return;
        if (!pending.submitted) return;

        var scan_buf: [PendingWrite.carry_max + 4096]u8 = undefined;
        @memcpy(scan_buf[0..pending.carry_len], pending.carry[0..pending.carry_len]);
        @memcpy(scan_buf[pending.carry_len..][0..data.len], data);
        const output = scan_buf[0 .. pending.carry_len + data.len];
        var marker_buffer: [write_done_marker.len + @sizeOf(PendingWrite.Id) + 1]u8 = undefined;
        const marker = std.fmt.bufPrint(&marker_buffer, "{s}{s}:", .{ write_done_marker, pending.id }) catch unreachable;
        if (std.mem.indexOf(u8, output, marker)) |start| {
            const status_line = output[start + marker.len ..];
            if (std.mem.indexOfAny(u8, status_line, "\r\n")) |end| {
                try self.finishWrite(gpa, std.fmt.parseInt(u8, status_line[0..end], 10) catch 1);
                return;
            }
        }

        pending.carry_len = @min(PendingWrite.carry_max, output.len);
        @memcpy(pending.carry[0..pending.carry_len], output[output.len - pending.carry_len ..]);
    }

    fn handleEnvGet(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        const leader_opt = self.getLeaderClient();
        const payload = if (leader_opt) |leader| leader.env_str orelse "" else "";
        try ipc.appendMessage(gpa, &client.write_buf, .EnvData, payload);
        client.has_pending_output = true;
    }

    fn handleEnvSet(_: *Daemon, gpa: std.mem.Allocator, client: *Client, env_str: []const u8) !void {
        std.log.info("handle env set payload={s}", .{env_str});
        try client.setEnv(gpa, env_str);

        try ipc.appendMessage(gpa, &client.write_buf, .Ack, "");
        client.has_pending_output = true;
    }

    fn handleLabelGet(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        const out = try label.labelsToU8(gpa, self.labels);
        defer gpa.free(out);
        try ipc.appendMessage(gpa, &client.write_buf, .LabelData, out);
        client.has_pending_output = true;
    }

    fn handleLabelSet(self: *Daemon, gpa: std.mem.Allocator, client: *Client, labels: []const u8) !void {
        std.log.info("handle label set payload={s}", .{labels});

        var kvs = label.LabelIterator.init(labels);
        while (kvs.next()) |kv| {
            if (kv.value.len == 0) {
                if (self.labels.fetchRemove(kv.key)) |existing| {
                    gpa.free(existing.key);
                    gpa.free(existing.value);
                }
                continue;
            }

            const owned_key = try gpa.dupe(u8, kv.key);
            errdefer gpa.free(owned_key);
            const owned_value = try gpa.dupe(u8, kv.value);
            errdefer gpa.free(owned_value);
            if (try self.labels.fetchPut(gpa, owned_key, owned_value)) |existing| {
                // fetchPut does NOT replace the key in the map, the old
                // key pointer stays. So free the new (unused) key and the
                // old value.
                gpa.free(owned_key);
                gpa.free(existing.value);
            }
        }

        try ipc.appendMessage(gpa, &client.write_buf, .Ack, "");
        client.has_pending_output = true;
    }

    fn handleLabelClear(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        var it = self.labels.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            gpa.free(entry.value_ptr.*);
        }
        self.labels.clearRetainingCapacity();
        try ipc.appendMessage(gpa, &client.write_buf, .Ack, "");
        client.has_pending_output = true;
    }
};

test "client loop restores prior signal handlers after the server connection closes" {
    const signals = [_]lib_posix.SIG{ .WINCH, .TERM, .HUP, .INT };
    var previous: [signals.len]lib_posix.Sigaction = undefined;
    const ignored: lib_posix.Sigaction = .{
        .handler = .{ .handler = lib_posix.SIG.IGN },
        .mask = lib_posix.sigemptyset(),
        .flags = 0,
    };
    for (signals, &previous) |sig, *action| {
        lib_posix.sigaction(sig, &ignored, action);
    }
    defer for (signals, &previous) |sig, *action| {
        lib_posix.sigaction(sig, action, null);
    };

    // Closing the peer makes the real client loop finish without a timer or
    // another process. It still installs and removes all its signal handlers.
    var sockets: [2]i32 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &sockets));
    lib_posix.close(sockets[1]);
    const result = try clientLoop(sockets[0], "", .{ .path = null, .token = null }, "test", std.testing.io);
    try std.testing.expectEqual(.detach, result.kind);
    try std.testing.expectEqual(@as(i32, -1), signal.sig_pipe[0]);
    try std.testing.expectEqual(@as(i32, -1), signal.sig_pipe[1]);
    for (signals) |sig| {
        var action: lib_posix.Sigaction = undefined;
        lib_posix.sigaction(sig, null, &action);
        try std.testing.expectEqual(lib_posix.SIG.IGN, action.handler.handler);
    }
}

test "daemon deinit leaves the caller-owned socket path intact" {
    var cfg = Cfg{ .socket_dir = "", .log_dir = "" };
    var socket_path = "/tmp/zmx-test/socket".*;
    var daemon = Daemon.init(std.testing.io, &cfg, "test", &socket_path);

    daemon.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("/tmp/zmx-test/socket", &socket_path);
}

test "terminal retains the configured scrollback without the default byte cap" {
    const alloc = std.testing.allocator;
    const cfg = Cfg{ .socket_dir = "", .log_dir = "" };
    var term = try initTerminal(alloc, std.testing.io, .{
        .cols = 80,
        .rows = 24,
        .xpixel = 0,
        .ypixel = 0,
    }, &cfg);
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();

    stream.nextSlice("first line\r\n");
    for (1..cfg.max_scrollback_lines) |_| stream.nextSlice("more output\r\n");

    const history = util.serializeTerminal(alloc, &term, .plain) orelse return error.TestUnexpectedNull;
    defer alloc.free(history);
    try std.testing.expect(std.mem.startsWith(u8, history, "first line\n"));

    // Exceed the limit comfortably because Ghostty prunes whole pages.
    for (0..cfg.max_scrollback_lines) |_| stream.nextSlice("more output\r\n");
    stream.nextSlice("latest line\r\n");

    const pruned_history = util.serializeTerminal(alloc, &term, .plain) orelse return error.TestUnexpectedNull;
    defer alloc.free(pruned_history);
    try std.testing.expect(std.mem.indexOf(u8, pruned_history, "first line") == null);
    try std.testing.expect(std.mem.indexOf(u8, pruned_history, "latest line") != null);
}

fn testDaemon() Daemon {
    return .{
        .io = std.testing.io,
        .cfg = undefined,
        .clients = .empty,
        .leader_client_fd = null,
        .session_name = "test",
        .socket_path = "",
        .running = true,
        .pid = 0,
        .created_at = 0,
    };
}

fn testClient(alloc: std.mem.Allocator, fd: i32, is_terminal: bool) !*Client {
    const c = try alloc.create(Client);
    c.* = .{ .alloc = alloc, .socket_fd = fd, .read_buf = try ipc.SocketBuffer.init(alloc), .write_buf = .empty };
    c.is_terminal = is_terminal;
    return c;
}

test "hasTerminalClient follows attach, detach and detach-all" {
    const alloc = std.testing.allocator;
    var daemon = testDaemon();
    defer daemon.clients.deinit(alloc);
    defer {
        for (daemon.operations.items) |op| alloc.free(op.data);
        daemon.operations.deinit(alloc);
    }

    // Real fds (pipes) so Client.deinit's close() is legal.
    const a = try lib_posix.pipe2(.{});
    const b = try lib_posix.pipe2(.{});

    try std.testing.expect(!daemon.hasTerminalClient());

    // A run/send/tail client doesn't count.
    const tail_client = try testClient(alloc, a[0], false);
    try daemon.clients.append(alloc, tail_client);
    try std.testing.expect(!daemon.hasTerminalClient());

    // An attach client does, until it disconnects.
    const term_client = try testClient(alloc, a[1], true);
    try daemon.clients.append(alloc, term_client);
    try std.testing.expect(daemon.hasTerminalClient());
    _ = daemon.closeClient(alloc, tail_client, 0, false);
    try std.testing.expect(daemon.hasTerminalClient());
    _ = daemon.closeClient(alloc, term_client, 0, false);
    try std.testing.expect(!daemon.hasTerminalClient());

    try daemon.clients.append(alloc, try testClient(alloc, b[0], true));
    try daemon.clients.append(alloc, try testClient(alloc, b[1], true));
    daemon.handleDetachAll(alloc);
    try std.testing.expect(!daemon.hasTerminalClient());
    try std.testing.expectEqual(@as(?i32, null), daemon.leader_client_fd);
}

test "a remaining attached terminal takes over when the leader disconnects" {
    const alloc = std.testing.allocator;
    var daemon = testDaemon();
    defer daemon.clients.deinit(alloc);
    defer {
        for (daemon.operations.items) |op| alloc.free(op.data);
        daemon.operations.deinit(alloc);
    }
    defer daemon.handleDetachAll(alloc);

    const a = try lib_posix.pipe2(.{});
    const b = try lib_posix.pipe2(.{});
    defer lib_posix.close(b[1]);
    try daemon.clients.append(alloc, try testClient(alloc, a[0], false));
    const leader = try testClient(alloc, a[1], true);
    leader.role = .legacy;
    leader.attachment_id = 1;
    try daemon.clients.append(alloc, leader);
    const follower = try testClient(alloc, b[0], true);
    follower.role = .legacy;
    follower.attachment_id = 2;
    try daemon.clients.append(alloc, follower);

    try daemon.setLeader(alloc, leader);
    daemon.handleDetach(alloc, leader, 1);
    // The fork recovers leadership through a queued claim, applied at flush.
    try std.testing.expectEqual(@as(?i32, null), daemon.leader_client_fd);
    try std.testing.expectEqual(@as(usize, 1), daemon.operations.items.len);
    try std.testing.expectEqual(.recover, daemon.operations.items[0].kind);
    try std.testing.expectEqual(follower.attachment_id, daemon.operations.items[0].source);
}

test "send queues PTY input without changing leader" {
    const alloc = std.testing.allocator;
    var daemon = testDaemon();
    daemon.leader_client_fd = 42;
    defer {
        for (daemon.operations.items) |op| alloc.free(op.data);
        daemon.operations.deinit(alloc);
    }

    daemon.handleSend(alloc, "hello");

    try std.testing.expectEqual(@as(?i32, 42), daemon.leader_client_fd);
    try std.testing.expectEqualStrings("hello", daemon.operations.items[0].data);
}

test "handleEnvGet returns leader client's environment variables including unsets" {
    const alloc = std.testing.allocator;
    var cfg = Cfg{
        .socket_dir = "/tmp",
        .log_dir = "/tmp",
    };

    var daemon = Daemon{
        .io = std.testing.io,
        .cfg = &cfg,
        .clients = .empty,
        .session_name = "test",
        .socket_path = try alloc.dupe(u8, ""),
        .running = true,
        .pid = 0,
        .created_at = 0,
    };
    defer daemon.deinit(alloc);

    const fds1 = try lib_posix.pipe2(.{});
    defer lib_posix.close(fds1[1]);
    var client1 = Client{
        .alloc = alloc,
        .socket_fd = fds1[0],
        .read_buf = try ipc.SocketBuffer.init(alloc),
        .write_buf = std.ArrayList(u8).empty,
    };
    defer client1.deinit(alloc);
    try client1.setEnv(alloc, "DISPLAY=:1\nSSH_AUTH_SOCK=/tmp/ssh-1\nKITTY_LISTEN_ON=unix:/tmp/kitty-1\n-WINDOWID\n");

    const fds2 = try lib_posix.pipe2(.{});
    defer lib_posix.close(fds2[1]);
    var client2 = Client{
        .alloc = alloc,
        .socket_fd = fds2[0],
        .read_buf = try ipc.SocketBuffer.init(alloc),
        .write_buf = std.ArrayList(u8).empty,
    };
    defer client2.deinit(alloc);
    try client2.setEnv(alloc, "SSH_AUTH_SOCK=/tmp/ssh-2\nWINDOWID=12345\nKITTY_LISTEN_ON=unix:/tmp/kitty-2\n-DISPLAY\n");

    const fds_req = try lib_posix.pipe2(.{});
    defer lib_posix.close(fds_req[1]);
    var client_req = Client{
        .alloc = alloc,
        .socket_fd = fds_req[0],
        .read_buf = try ipc.SocketBuffer.init(alloc),
        .write_buf = std.ArrayList(u8).empty,
    };
    defer client_req.deinit(alloc);

    try daemon.clients.append(alloc, &client1);
    try daemon.clients.append(alloc, &client2);

    // No leader yet -> handleEnvGet returns empty string payload
    try daemon.handleEnvGet(alloc, &client_req);
    try std.testing.expect(client_req.write_buf.items.len > 0);
    client_req.write_buf.clearRetainingCapacity();

    // Set client1 as leader
    try daemon.setLeader(alloc, &client1);
    try std.testing.expectEqual(@as(?i32, fds1[0]), daemon.leader_client_fd);
    try daemon.handleEnvGet(alloc, &client_req);
    // Wire message: [Header][Payload]
    const pay1 = client_req.write_buf.items[@sizeOf(ipc.Header)..];
    try std.testing.expectEqualStrings("DISPLAY=:1\nSSH_AUTH_SOCK=/tmp/ssh-1\nKITTY_LISTEN_ON=unix:/tmp/kitty-1\n-WINDOWID\n", pay1);
    client_req.write_buf.clearRetainingCapacity();

    // Switch leader to client2
    try daemon.setLeader(alloc, &client2);
    try std.testing.expectEqual(@as(?i32, fds2[0]), daemon.leader_client_fd);
    try daemon.handleEnvGet(alloc, &client_req);
    const pay2 = client_req.write_buf.items[@sizeOf(ipc.Header)..];
    try std.testing.expectEqualStrings("SSH_AUTH_SOCK=/tmp/ssh-2\nWINDOWID=12345\nKITTY_LISTEN_ON=unix:/tmp/kitty-2\n-DISPLAY\n", pay2);
    client_req.write_buf.clearRetainingCapacity();

    // Client2 updates env
    try daemon.handleEnvSet(alloc, &client2, "DISPLAY=:99\n");
    try daemon.handleEnvGet(alloc, &client_req);
    const pay3 = client_req.write_buf.items[@sizeOf(ipc.Header)..];
    try std.testing.expectEqualStrings("DISPLAY=:99\n", pay3);
}

test "client environment survives replacement allocation failure" {
    const alloc = std.testing.allocator;
    const fds = try lib_posix.pipe2(.{});
    defer lib_posix.close(fds[1]);
    var client = Client{
        .alloc = alloc,
        .socket_fd = fds[0],
        .read_buf = try ipc.SocketBuffer.init(alloc),
        .write_buf = .empty,
    };
    defer client.deinit(alloc);
    try client.setEnv(alloc, "DISPLAY=:1\n");

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, client.setEnv(failing.allocator(), "DISPLAY=:2\n"));
    try std.testing.expectEqual(@as(usize, 0), failing.freed_bytes);
    try std.testing.expectEqualStrings("DISPLAY=:1\n", client.env_str.?);

    try client.setEnv(alloc, "DISPLAY=:3\n");
    try std.testing.expectEqualStrings("DISPLAY=:3\n", client.env_str.?);
    try client.setEnv(failing.allocator(), "");
    try std.testing.expectEqual(@as(?[]u8, null), client.env_str);
}
