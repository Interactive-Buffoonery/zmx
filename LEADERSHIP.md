# Typed terminal attachments

Typed attachments use the existing AMX socket contract with an 8-byte header
and the 4-byte legacy Init/Resize payload. Payload integers below are little
endian. Lengths are exact unless a trailing byte batch is stated.

Two shapes were considered: extending legacy Init/Input, or adding typed
messages. Extensions are ambiguous to old daemons and cannot distinguish user
input from terminal replies. Additive messages provide positive acceptance and
keep old layouts unchanged.

| Tag | Payload |
| --- | --- |
| 26 AttachRole | version u8 (=1), role u8 (1 Watch, 2 Interactive), rows u16, columns u16 |
| 27 AttachAccepted | attachment ID u64, role revision u64 |
| 28 Authority | request: empty; response: leader attachment ID u64 (0 means none), authority epoch u64, rows u16, columns u16 |
| 29 UserBatch | attachment ID u64, revision u64, rows u16, columns u16, nonempty bytes |
| 30 TerminalReply | attachment ID u64, revision u64, authority epoch u64, nonempty bytes |
| 31 TakeOver | attachment ID u64, revision u64, rows u16, columns u16 |
| 32 RequestedSize | attachment ID u64, revision u64, rows u16, columns u16 |
| 33 Downgrade | attachment ID u64, revision u64 |

Clients must receive AttachAccepted before using the typed contract. An old
daemon ignores tag 26: unsupported/timeout is terminal, with no Init, legacy
input or session-creation fallback. `zmx watch NAME` implements this rule and
connects only to an existing socket. It does not read stdin or forward terminal
replies. Ctrl-C exits. The diagnostic client prints raw PTY output to stdout
and authority updates to stderr.

Watch is permanent for that connection. Its dispatch allowlist permits only
Authority, Info, History, CwdQuery, LabelGet and Detach. This blocks repeated
Init/AttachRole, Input, Send, Run, Write, injected Output, resizing, terminal
replies, takeover, environment/label mutation, Kill and DetachAll. Downgrade
turns an interactive connection into permanent Watch, increments its revision,
drops its unforwarded operations, and clears its leadership while retaining
the grid. Closing a connection has the same authority/queue cleanup. Reconnect
gets a new ID, with no restored claim.

The client that creates a non-task session is its first leader. The first valid
legacy Init or typed Interactive handshake consumes this one-use creation right;
Watch and automation never consume it. Automation classification permanently
removes creation eligibility for that connection, including after legacy Init;
normal user input can still claim leadership. Creator identity is the first
terminal handshake on a fresh daemon, rather than a token carried across the fork. The
creator keeps authority until another client claims, it disconnects, or it
downgrades to Watch. Task sessions have no creation right. A typed attachment
to an existing session never claims or resizes. The creator's handshake grid and
subsequent resizes use the ordered leader path, preserving kernel pixels when
no pixel size is supplied. A full operation queue closes the creator connection
before accepting its handshake or consuming creation; a new connection may
claim once capacity is available.
Legacy Init stores requested dimensions and serializes the current terminal.
A follower RequestedSize stores dimensions only unless it follows that
attachment's queued input or takeover; then it is ordered after that claim.
Cells must be 1–4096 in each dimension.

Leaderless recovery applies only to legacy terminal attachments (Mac panes)
that have not been classified as automation. This includes task sessions.
While no client leads, such an attachment's Init, Resize or ResizePixels
queues an ordered recovery claim with its requested size. The claim applies
only if the session is still leaderless when it reaches the queue head, so
earlier queued input or takeover wins. Whenever any client disconnects, or
the leader downgrades, and the session is leaderless, the same claim is
queued for the attachment whose Init, Resize or ResizePixels arrived most
recently. awesoMux sends its pane's attach client SIGWINCH on focus, so the
pane last looked at wins. A typed leader whose socket closes holds the
session leaderless for 5 seconds to preserve the grid across a brief reconnect.
Other departures leave the deadline in place. Any claim, including a Mac
pane's resize, ends the wait. A downgrade elects at once. A reconnected typed
client must claim leadership again. Before replaying a re-attaching pane,
the daemon attempts to flush queued operations. If an earlier PTY write is
blocked, recovery stays queued and the snapshot can use the previous grid.
Automation is classified only before Init, so a client that sends Init and
then Send or Run stays a legacy terminal.

All PTY writes use one bounded daemon operation queue (256 KiB of payload,
4096 operations). Queue capacity and payload ownership are reserved before
acceptance. A user batch or explicit takeover applies its validated size and
sets leadership immediately before its first byte (or at its empty takeover
barrier). A partially written batch holds the front of the queue; later input,
resize and takeover operations cannot overtake it. Ordinary takeover preserves
other eligible queued user input. There is no automatic retry/replay and no
per-batch acknowledgment; callers must not retry ambiguous sends. A full queue
rejects the new operation without claiming leadership.

Replies are accepted only from the current interactive leader and only for the
current epoch. Explicit takeover, actual leader change, disconnect or leader downgrade
changes the epoch. A size-only change broadcasts the grid without changing the
epoch. Queued replies are checked again before forwarding. Already forwarded
bytes cannot be withdrawn. Automation Send does not claim or resize. Watch
attachments affect neither synthetic focus reports nor fallback DA responses.
A typed leader suppresses the daemon's fallback DA response.

Legacy `attach` works with older AMX daemons and uses `isUserInput` to classify
its stdin stream. The daemon drops recognized replies from legacy followers.
When one read contains both replies and keystrokes, the daemon classifies the
whole payload together.

Run `python3 test/leadership.py ./zig-out/bin/zmx` under the host's heavy
gate. The maintained real-socket harness covers watch mutation bypasses,
positive handshake/no legacy fallback, typed attach/resize non-election, Mac
pane recovery and most-recent election, the typed-leader grace period,
explicit takeover, leader disconnect, retained-grid reattach, per-batch size,
concurrent batch contiguity, stale replies, queued reply invalidation, and
queued-input downgrade. The fresh-session cases cover creator cell/pixel
settling, exact pre-input CPR/OSC reply and lone-ESC bytes, creator yield,
typed retained-grid and legacy recovering reattach, typed task non-election,
and Watch-first ordering, through both legacy and typed handshakes. The
fixture records kernel PTY size and actual input receipts. The harness
exercises the daemon socket and PTY directly.

## Queue regression checks

`test/leadership_regressions.py` exercises malformed Watch History requests,
typed and legacy coalesced input followed by resize, queued cell/pixel sizing,
and pixel retention on subsequent input. History accepts only an empty payload
(plain) or exactly one supported format byte; malformed requests are ignored.

Reply epochs change on explicit takeover or an actual leader change.
Resize validity separately tracks uninterrupted ownership: another batch by the same leader preserves its queued
resize, while an intervening leader change, disconnect or downgrade invalidates
it. A resize following a pending claim is bound to that claim and the ownership
epoch it establishes, not the leader at receipt. Per-attachment pixel preferences
are captured in ordered operations; missing pixel preferences preserve the current kernel dimensions. Pixel updates never
bypass queued input, and a full queue rejects the new resize without terminating
the daemon or evicting accepted work.

The regression fixture independently samples TIOCGWINSZ while its PTY reader is
paused. A 128 KiB batch exceeds PTY capacity, so later resize/takeover barriers
must remain blocked until its tail drains. The harness saturates the 4096-entry
operation queue, checks same daemon/child liveness, verifies complete batch
receipts after unblocking, and checks queued revocation and unsolicited Authority
notifications. These socket checks do not replace native or device acceptance.

Legacy keyboard classification accepts a payload beginning with a C0 control
(except ESC) or DEL, plus ordinary CSI arrows, Shift-Tab and Home/End (including
modified Home/End). Standalone ESC while not the current leader remains an
explicit legacy limitation: it is ambiguous with a terminal reply prefix. No
timeout or guessing heuristic elects a leader on ESC. No-leader DA fallback
also runs with legacy followers attached. Input and size-only changes from the same leader
keep the reply epoch; explicit takeover still invalidates outstanding replies.
Watch requires acceptance within one elapsed monotonic second, independent of
output traffic; SessionEnd before acceptance is an unsupported failure.

## Upstream package integration

The AMX header stays eight bytes: tag at byte 0, little-endian payload length
at bytes 1–4, and zeroed reserved bytes at 5–7. It does not adopt upstream's
versioned header or renumber tags 14–33. The existing 552-byte Info payload
retains daemon_pid in its tail. New Capture requests use tag 34 with an
eight-byte payload (format u8, three reserved bytes, scrollback rows u32);
Unsupported uses tag 255. Capture remains outside typed Watch and Interactive
allowlists. Legacy history requests remain compatible with running AMX daemons.

## Managed sessions

Pass `--managed-watch-key-file <absolute-path>` before the session name on
`create` or `attach`. This works alongside `--labels` and a trailing command,
including a local carrier that runs SSH. Clear an inherited `ZMX_SESSION`
before attaching on behalf of the app. Use `attach --existing NAME` for a
retained session.

For a new daemon the launcher supplies 32 random raw bytes in a 0600 regular
file it owns. Keep the file in a private directory and use a filename
independent of the key. zmx rejects symlinks and invalid files before starting
the daemon. The file is closed and only a verifier is kept at launch. The
supervisor owns the file and can remove it once the daemon starts. The app
needs the same key if it will authorize Watch after relaunch. Existing daemons
keep their current mode and key even if an attach supplies a different file.

On the existing 552-byte `Info` reply, byte 545 is `1` for managed mode.
Standalone and retained legacy daemons return `0`. The daemon PID remains at
byte 548. Native attach uses the existing Init/Input protocol, so it can
reattach and replay without the key.

To open typed Watch, first query `Info` on the same connection and verify the
socket peer and daemon incarnation against the app's target before sending the
key. For a managed daemon send tag 26 with a 38-byte payload. Its first six
bytes are version `2`, role `1`, rows `u16` and columns `u16` (little-endian).
Append the 32 raw key bytes. After `AttachAccepted`, read Authority, the
snapshot, and live Output in the usual typed stream. Standalone daemons still
use the six-byte version-1 request. The diagnostic `zmx watch` uses version 1.

Managed daemons return tag 255 with ASCII payload `managed-session` for
version-1 Watch, typed Interactive and its requests, `Send`, `Run`, `Write`,
`WriteSync`, the `write-sync` capability query, client-sent `Output`, `Tail`,
`History`, `Capture`, `EnvGet`, `DetachAll`, `Switch` and `LabelClear`. A
connection receives PTY output only after native Init or successful Watch
authentication. The supervisor owns its grants and closes the Watch connection
on revocation. Same-user processes can still use native attach or access
same-user files.

Nested managed attach is rejected because a session switch carries only a name.
For refused Run and Tail requests the daemon also sends TaskComplete with
exit code 1 so older clients stop waiting. The previous tail CLI ignores
that exit code and returns success. Older clients that never send a
request receive no output. Use a matching CLI for accurate refusal messages.
