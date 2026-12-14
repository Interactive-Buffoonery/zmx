<h1>
<p align="center">
  <img src="./logo.png" alt="Logo" width="128">
  <br>zmx
</h1>
<p align="center">
  Session attach/detach for the terminal.
  <br />
  <a href="https://zmx.sh">Docs</a>
  ·
  <a href="https://bower.sh/you-might-not-need-tmux">You might not need tmux</a>
  ·
  Sponsored by <a href="https://pico.sh">pico.sh</a>
</p>

> [!NOTE]
> This is an [awesoMux](https://github.com/Interactive-Buffoonery/awesomux)-maintained
> fork of [`neurosnap/zmx`](https://github.com/neurosnap/zmx), vendored as the
> `amx` persistent-session backend. Fork additions on top of upstream:
>
> - **AMX out-of-band protocol** — a status channel (`AMX_STATUS_FILE`/`AMX_STATUS_TOKEN`),
>   `attached`/`session-end` events, and a cwd query, so the parent app can observe
>   sessions without scraping the PTY.
> - **Reported directory** — `zmx reported-cwd <name>` prints the last OSC 7
>   directory from that daemon without a trailing newline. This can differ
>   from the local foreground job’s directory during SSH. Reports of 256
>   bytes or longer are rejected because the daemon may have clipped them.
> - **Slow attachments** — a subscriber that falls more than 8 MiB behind
>   live output disconnects. Reattach to replay retained scrollback. The
>   initial replay does not count toward the live output limit.
> - **Existing-only attach** — attach to a verified live session without creating one.
> - **Typed roles and authority** — watch-only or interactive clients, explicit takeover,
>   leaderless recovery with reconnect grace, and an ordered input/resize queue.
> - **Managed sessions** — supervisors can restrict direct automation and require a
>   key for typed Watch while keeping native attach available.
> - **Framed list metadata** — Base64 paths and commands, with reserved label names.
> - **Daemon-liveness verification** — retry probes and recover refused sockets;
>   timeouts and incompatible replies preserve the socket and fail the attach.
> - **Reattach replay repairs** — preserve full scrollback, primary/alternate screens,
>   cursor shape, palette, tab stops, wrap mode, and retained margins.
> - **Mouse-report gating fixes** — stale SGR mouse reports are dropped when the
>   effective mouse mode disagrees, instead of landing as literal text.
> - **Real session-end exit codes** — the daemon reports the trailing command's actual
>   exit status instead of a hardcoded `0`.
>
> Upstream's MIT license is retained (see [`LICENSE`](./LICENSE)). General fixes may be
> proposed upstream; the AMX protocol is awesoMux-specific and stays a fork feature.

## features

- Persist terminal shell sessions
- Ability to attach and detach from a shell session without it being killed
- Native terminal scrollback
- Multiple clients can connect to the same session
- Re-attaching to a session restores previous terminal state and output
- Send commands to a session without attaching to it
- Print scrollback history of a terminal session in plain text
- Works on mac and linux
- Use `zmx` as a zig package
- This project does **NOT** provide windows, tabs, or splits

## demos

- [zmx - intro](https://youtu.be/UIXj0_rhPgI)
- [zmx - ai portal](https://youtu.be/CV3skPYHP4Q)

## docs

The linked site describes upstream zmx. This fork keeps the AMX socket wire
contract and the additions listed above; its CLI and Zig package must use a
fork daemon. Upstream's versioned header and tag numbers are not interchangeable
with AMX. See [LEADERSHIP.md](LEADERSHIP.md) for typed attachments.

Full documentation is available at **[https://zmx.sh](https://zmx.sh)**:

- [Install & Usage](https://zmx.sh/getting-started)
- [Shell Integration](https://zmx.sh/shell-integration)
- [SSH Workflow](https://zmx.sh/ssh)
- [Zig Package](https://zmx.sh/zig-package)
- [Configuration & Debugging](https://zmx.sh/configuration)
- [Architecture & Philosophy](https://zmx.sh/architecture)
- [Community Tools](https://zmx.sh/community)

## build

Requires Zig `v0.17.0`:

```bash
# Build debug binary (./zig-out/bin/zmx)
zig build

# Install release binary to ~/.local/bin
zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

See [CONTRIBUTING.md](./CONTRIBUTING.md) for testing, local debugging, and contribution guidelines.

## Fork usage

Run `zmx help` (or `amx help` for the bundled binary) for commands and examples.

`attach --existing <name>` requires a responsive daemon. It preserves the
socket on failure and is mutually exclusive with `--labels`. Ordinary attach
creates missing sessions and recovers refused sockets. A probe timeout or
incompatible reply leaves the socket in place so the running session can be
retried. See [the reconnect regression](test/reconnect.py).

`watch <name>` opens a read-only attachment to an existing session. It
requires positive acceptance within one second, prints raw PTY output to
stdout and authority updates to stderr, and exits on Ctrl-C. A normal session
end exits with status 0. Watch exits with status 1 if the stream disconnects
early, including after an explicit detach or when a slow reader falls more
than 8 MiB behind. Run the command again to reconnect and receive a fresh
snapshot. See [LEADERSHIP.md](LEADERSHIP.md) for the handshake.

### List output

`list` emits tab-separated `key=value` fields, one session per line. Parse by
key because optional fields may be absent. Split records and fields before
decoding the standard Base64 values in `cwd_b64` and `cmd_b64`. The
`daemon_pid` field identifies the session daemon, while `pid` identifies its
shell or command. A zero `daemon_pid` indicates an older daemon.

For the upstream session picker, replace its verbose-list parsing and
display formatting with this `zmx list --short` loop, which uses names only.

```bash
display=$(zmx list --short 2>/dev/null | while IFS= read -r name; do
  if [[ -n "$prefix" ]]; then
    [[ "$name" == "$prefix"* ]] || continue
    name=${name#"$prefix"}
  fi
  printf '%s\n' "$name"
done)
```
