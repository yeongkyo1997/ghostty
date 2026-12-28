# Coding Standards

For reviews. These are about what the compiler and `zig fmt` can't check.

## Running out of memory

A change of state that allocates more than once can fail halfway. Test it with
`std.testing.FailingAllocator`, and let each allocation fail in turn until the
change succeeds. A tripwire only fails at the points that it names, so it
misses the states in between. "Terminal: resize of a deferred primary screen
out of memory" in `src/terminal/Terminal.zig` is an example.

After the failure, the test uses the state: print, switch screens, resize.

## Behavior for one platform in `src/terminal`

All platforms and the users of libghostty share this code. Check that new
behavior for one of them holds in each of these:

- Both screens, and switching with modes 47, 1047, and 1049
- A full reset, with and without an alternate screen
- Snapshots, which need all screens to have the size of the terminal
- The C API, if the behavior hangs on a flag that it can set
