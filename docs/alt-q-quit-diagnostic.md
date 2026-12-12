# Alt+Q quit failure: pty-host pump loop

Status: **resolved** (root cause proven and fixed; verified in CI run
48693320692)

This report is self-contained. It describes a CI failure in the Minecode
terminal application, the actual root cause, how the diagnosis ruled out the
initially suspected cause, the fix, and the verification. No prior knowledge of
the codebase is assumed.

## 1. Summary

Minecode is a terminal application: VS Code's editor and workbench ported to a
native Text UI (TUI). `Alt+Q` is the quit shortcut. An installed-TUI end-to-end
test runs a workspace task and then quits the application with `Alt+Q`.

On macOS CI the `tasks.e2e` test failed at the implicit quit:

```
AssertionError: Minecode did not quit cleanly: None
dsl.ScriptError: .../tasks.e2e:20: expect file("task-output") equals "done"
  --timeout 40: implicit quit failed: Minecode did not quit cleanly: None
```

The task assertion itself passed; only the cleanup quit failed. The applied
workaround (retrying `Alt+Q` in the test harness) was rejected because it
masked the real defect.

**Root cause:** after a reusable task terminal exited, the pty-host pump loop
kept re-processing that same, already-exited terminal forever. The main loop
never returned to poll stdin, so the harness's `Alt+Q` bytes were never read.
The failure was not an `Alt+Q` encoding/decoding problem.

**Fix:** advance the pump's instance index when disposing an exited terminal
leaves a reusable terminal mounted; only re-check the same index when disposal
actually removed the instance. The rejected retry workaround is reverted.

## 2. Why the CI error is misleading

`scripts/e2e/cases/tasks.e2e` runs a workspace task and then expects the task to
create `task-output` containing `done`. At the time of the incident the Python
driver ran the steps inside an `ExitStack`. If a step fails, that step's error is
raised directly. Only after every step succeeds does the stack close; an error
while closing is wrapped as:

```python
raise steps[-1].error(f"implicit quit failed: {error}") from error
```

`steps[-1]` names the final `expect file(...)` step, even though that step
passed. The presence of `implicit quit failed` proves the task test itself
succeeded and only the quit failed.

## 3. Background: pty host, tasks and terminal reuse

- The workbench enables the pty-host transport (`src/tui/app.zig` sets
  `pty_host = true`). Terminals can therefore be host processes managed by a
  separate pty-host process rather than in-process native PTYs.
- The window loop polls the pty-host socket. When readable, it calls
  `TerminalHostLoop.pumpPtyHost` (`src/tui/workbench.zig`), which walks the
  terminal instances, drains their output and handles exited processes.
- Task terminals are reusable by design. `shouldReuseTaskTerminal`
  (`src/tui/workbenchWindow.zig`) returns true unless the task is a background
  task, requests `panel: "new"`, or sets `presentation.close`. The task's
  terminal therefore stays mounted after the process exits.
- `disposeExitedTerminal` intentionally keeps a reusable terminal mounted,
  prints the "Terminal will be reused by tasks..." message once, and returns
  without removing the instance.
- `TerminalInstance.hostExitReady()` reports `host.exit != null`. Reading the
  exit with `host.takeExit()` does not clear that record, and the instance's
  stable `exit` field is set separately by `onProcessExit`.

## 4. Root cause

`pumpPtyHost` used `continue` after handling an exited host instance without
advancing the index:

```zig
var index: usize = 0;
while (index < service.instanceCount()) {
    const instance = service.instanceAt(index).?;
    changed = (instance.feedOutput() catch false) or changed;
    if (instance.hostExitReady()) {
        instance.onProcessExit();
        self.workbench.disposeExitedTerminal(instance) catch |err| { ... };
        continue; // <-- the index never advances
    }
    index += 1;
}
```

The `continue` assumes `disposeExitedTerminal` removed the instance. That is
true for a non-reused terminal, but **not** for a reusable task terminal: the
instance remains at the same index, `hostExitReady()` remains true, and the loop
processes it again immediately — forever. The pump never returns, so the event
loop never polls stdin, renders frames, or dispatches input.

For the E2E test this means:

1. The task process exits with code 0.
2. `ActiveTask.finish` runs to completion.
3. `pumpPtyHost` starts processing the exited reusable terminal and loops.
4. The harness sends `Alt+Q`; those bytes sit unread in the terminal input
   buffer.
5. The quit timeout expires; the application is still alive.

This is also a real UI freeze for users: running a normal (non-background) task
in a pty-host terminal and letting it exit makes the window loop spin instead of
returning to the input/render loop.

## 5. Evidence

Temporary instrumentation logged raw input chunks, decoded keys, quit
resolution, task finalization and terminal disposal to the app's `main.log`.
It was run on a debug branch that also reverted the rejected E2E retry, and a
macOS CI rerun reproduced the original failure.

Key log sequence (abridged; timestamps from the failing run):

```
01:34:14.923 terminal-exit id=1
01:34:14.924 task-exited id=vscode.npm.script,e2e-check,... code=0
01:34:14.924 task-finish start ...
01:34:14.924 task-finish removed
01:34:14.924 task-finish running-cleared
01:34:14.924 task-finish started-signalled
01:34:14.924 task-finish process-ended-fired
01:34:14.924 task-finish inactive-fired
01:34:14.924 task-finish end-fired
01:34:14.924 task-finish before-destroy
01:34:14.924 task-finish destroyed
01:34:14.924 dispose-exited-terminal id=1 reuse=true reason=process
01:34:14.924 dispose-exited-terminal id=1 reuse-branch
01:34:14.925 dispose-exited-terminal id=1 reuse=true reason=process
01:34:14.925 dispose-exited-terminal id=1 reuse-branch
... (the same pair repeats for the whole 15 s quit timeout) ...
01:34:30.074 dispose-exited-terminal id=1 reuse-branch
```

The log grew to about **379,000 lines** of the same two messages. There are no
subsequent `read`/`decoded`/`quit-check` entries: the application never read
the harness's `Alt+Q`. The task itself exited cleanly and its lifecycle
listeners completed.

This rules out the initially suspected **split-ESC** explanation: there was no
two-chunk `1b` / `71` input, no decoded `Escape`, and no quit-resolution log.
The harness had sent the chord, but the app was not reading input at all.

### Why it was intermittent locally and on some CI runs

The bug requires the terminal to be a **pty-host process** and to be
**reusable**. When the pty host is unavailable, the app falls back to in-process
terminals; their exit fd is closed/consumed by `onProcessExit`, so the same
instance does not stay readable and the loop does not spin. The fallback path
therefore hides the bug, which explains why local runs and some CI runs passed.

## 6. Fix

In `src/tui/workbench.zig` (`TerminalHostLoop.pumpPtyHost`):

```zig
if (instance.hostExitReady()) {
    instance.onProcessExit();
    self.workbench.disposeExitedTerminal(instance) catch |err| {
        self.failure = err;
    };
    // A reusable task terminal stays mounted with its host exit state
    // intact, so this index must advance or the pump will re-process the
    // same exited process forever. Disposal of a non-reused instance
    // shifts the next instance into this index, which must be checked.
    if (index < service.instanceCount() and service.instanceAt(index).? == instance) index += 1;
    continue;
}
index += 1;
```

When disposal removed the instance, the next instance shifts into the current
index and is checked immediately (no increment). When disposal kept the
reusable instance, the index advances and the pump terminates normally.

The rejected E2E retry (`8aa4997a`, `test(e2e): retry split Alt+Q when
quitting`) is reverted: the failure was not the chord, and retrying the quit
only hid a loop that had to be fixed in the pump.

## 7. Verification

- The instrumented macOS CI run **without** the fix reproduced the failure and
  produced the 379k-line pump loop log.
- The instrumented macOS CI run **with** the fix passed the complete installed
  TUI suite, including `tasks.e2e` and `hover.e2e`, with the retry reverted.
- The clean fix on `main` (`46c198c6`) passed the full CI matrix in run
  <https://github.com/chendesheng/minecode/actions/runs/48693320692>,
  including `macOS (build & e2e)` and the installed-TUI `tasks.e2e` case.
- Local checks: `zig build check`, `zig build check-tests`, `zig build
  test-tui`, formatting and diff checks.
- Regression coverage: the installed-TUI `tasks.e2e` case now runs through the
  pty-host path on CI. Before the fix it hangs the window loop after the task
  exits; with the fix the task exits, input is read, and the quit completes.
  This is the layer that originally caught the defect and the layer that now
  verifies it.

## 8. Secondary risk: split ESC is a separate issue (not this failure)

`Alt+Q` is encoded by xterm-compatible terminals as two bytes, `ESC` then `q`;
`Escape` followed by `q` is byte-for-byte identical. Minecode's decoder commits
a trailing lone `ESC` immediately as the `Escape` key, so if the two bytes ever
arrive in separate reads, the chord is lost. This is reproducible by writing
the bytes separately, and it is a real input-layer risk.

It is **not** the cause of this CI failure: the instrumentation shows the app
did not read input at all while the pump loop was spinning. If the split case
is addressed later, the conventional terminal solution is a 25–50 ms ESC
disambiguation window (Neovim defaults to 50 ms via `ttimeoutlen`; ncurses uses
25 ms via `ESCDELAY`), together with a fix for the hover dismissal timing that
an earlier delayed-ESC experiment exposed. Shrinking the window to 5–10 ms is
not a fix; it only makes the race rarer and tests flaky.

## 9. Current state and references

- The clean fix and the retry revert are on `main` at `46c198c6`
  (`fix(tui): stop pty host pump on exited task`).
- The instrumented debug branch (`debug/alt-q-instrumentation`) was diagnostic
  only, was not merged, and was deleted after verification.
- The earlier rejected workaround commit is `8aa4997a`, reverted by the clean
  fix.
- The secondary split-ESC risk remains an input-layer issue for future work; it
  did not cause this failure and no ESC decoder change is part of the fix.

References:

- Failing CI run (first report):
  <https://github.com/chendesheng/minecode/actions/runs/48664742077>
- Instrumented reproduction (no fix; log artifact):
  <https://github.com/chendesheng/minecode/actions/runs/48688305443>
- Instrumented verification (with fix):
  <https://github.com/chendesheng/minecode/actions/runs/48691652772>
- Final clean fix verification:
  <https://github.com/chendesheng/minecode/actions/runs/48693320692>
- Fix commit: `46c198c6` (`fix(tui): stop pty host pump on exited task`)
- Rejected workaround: `8aa4997a` (`test(e2e): retry split Alt+Q when
  quitting`)
- Pump loop: `src/tui/workbench.zig` (`TerminalHostLoop.pumpPtyHost`)
- Reuse policy: `src/tui/workbenchWindow.zig` (`shouldReuseTaskTerminal`,
  `disposeExitedTerminal`)
- Terminal exit: `src/vs/workbench/contrib/terminal/browser/terminalInstance.zig`
  (`onProcessExit`, `hostExitReady`)
- Task finalization:
  `src/vs/workbench/contrib/tasks/browser/abstractTaskService.zig`
  (`ActiveTask.finish`)
- Current E2E harness: `scripts/e2e/session.zig`, `scripts/e2e/runner.zig`,
  `scripts/e2e/cases/tasks.e2e`

## 10. Glossary

- **TUI**: text user interface; the terminal application itself.
- **PTY**: pseudo-terminal. The E2E harness launches the app with a PTY; the
  app's terminals are either in-process native PTYs or children of a pty-host
  process.
- **pty host**: a separate process that owns terminal PTYs and communicates
  with the window over a socket.
- **Raw mode**: terminal mode with canonical processing, echo and signal keys
  disabled, so input arrives as bytes immediately.
- **Reusable task terminal**: a task terminal kept mounted after exit so the
  next run of the same task can reuse it.
- **Installed-TUI E2E**: the Zig harness that launches the real installed
  binary in a PTY, types scripted keys, parses the rendered screen and quits
  the app with `Alt+Q`.
