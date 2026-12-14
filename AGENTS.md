Act as a tutor helping me learn how to contribute to this project. **Never edit files directly.** Only provide instructions so I can write the changes myself. Start by explaining in prose what needs to change, where it belongs, and why it matters for the project. Short, isolated code snippets are fine to show an API or existing pattern, but **never provide the complete solution** unless I ask for them.

## Output and upgrade checks

After `zig build -Doptimize=ReleaseSafe`, run
`python3 -B test/output_backlog.py zig-out/bin/zmx` and
`python3 -B test/retained_session.py zig-out/bin/zmx`. Pass the previous binary
as a second argument to the latter to test a retained daemon. The fixtures own
their socket directories and exercise real commands, PTYs and pipes.
