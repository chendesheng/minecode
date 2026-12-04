# Windows CI full-test-suite hang

**Status:** a Git child handle-inheritance leak was reproduced and mitigated
on 2026-12-03. The Windows matrix entry is restored in
`.github/workflows/ci.yml` together with a 30-minute `Test` step timeout, so a
hang fails the job instead of occupying a runner. The restored Windows native
job passed in
[run 47005501135](https://github.com/chendesheng/minecode/actions/runs/47005501135).
The same tree passed Windows CI twice before the previous rebase; one run hung
for 63 minutes and a rerun hung for 30 minutes, both without test output.

On 2026-12-04, both attempts of revision `cecf2684` in
[run 47240749185](https://github.com/chendesheng/minecode/actions/runs/47240749185)
timed out at the native test step. A newer revision passed all Windows tests,
so the recurrence is intermittent and its exact blocked test is not known.
The Windows build now applies a build-local Zig 0.17.1 process-spawn backport
to prevent unrestricted handle inheritance for every application/test spawn.
The per-test timeout and preserved test logs help diagnose any remaining stall.
Native CI validation is required before declaring the recurrence resolved.

## Affected revision

| Item | Value |
| --- | --- |
| Branch | `scm-status-bar-checkout-sync` |
| Hanging revision | `bf3ba921b593f0cdf3ca244444cbd8e68104352a` |
| Windows-green revision | `add9b9192e917245216f210007fdeb560d4e4f50` |
| Rebase base | `04b7425a fix(terminal): hold split bracketed paste` |
| Windows-restored base | `ba1f96ce fix(icons): resolve icons through theme contracts` |
| CI run | https://github.com/chendesheng/minecode/actions/runs/46889834834 |
| Hung Windows job | `143490601973` (canceled after ~63 minutes) |
| Rerun | run attempt 2, canceled after ~30 minutes |
| Validation run | https://github.com/chendesheng/minecode/actions/runs/47005501135 |

The delta between the green and hanging revisions is the rebase onto
`04b7425a` plus a two-line validation-count update. The Git operation-manager
code is unchanged. `main` at `04b7425a` passed its own Windows CI, and Linux,
macOS and `aarch64 musl` passed for `bf3ba921`.

## Symptom

The Windows job reaches the `Test` step and never finishes. In
`.github/workflows/ci.yml` the step redirects the suite:

```powershell
zig build test --summary all > test.out 2> test.err
```

so the CI log is empty while it runs, and at the time the step had no
`timeout-minutes`.
The suite normally takes 12-20 minutes on Windows. A prior hang was caused by
`git.cancelOperation` waiting on a blocked Windows child-process read; the
cancellation path now terminates the child directly, and the Windows
cancellation test no longer starts a live child. The current hang is therefore
suspected to be either a timing-dependent teardown wait in another async Git
test or a runner/environment stall.

## Reproduction

Mirror the CI environment: Windows x64 (`windows-latest`), Git for Windows,
ripgrep, Node 20+, Zig 0.17.1, PowerShell.

```powershell
$sha = "bf3ba921b593f0cdf3ca244444cbd8e68104352a"
git clone <repo-url> C:\minecode-hang
cd C:\minecode-hang
git checkout $sha
git submodule update --init --depth 1

# Zig 0.17.1, git, rg and node must be on PATH
cd host
npm ci --ignore-scripts
cd ..

zig build

# In one terminal:
zig build test --summary all *> test.log
```

Run it more than once; the hang has been intermittent. If Defender is active,
add the checkout and its `.zig-cache` to the exclusions for the run and retry.

Compare with the known-good revision on the same machine:

```powershell
git checkout add9b9192e917245216f210007fdeb560d4e4f50
git submodule update --init --depth 1
zig build
zig build test --summary all *> test-good.log
```

- Good passes, hanging revision hangs: treat as a real regression and collect a
  dump.
- Both pass intermittently: runner or timing issue; capture a dump from a hang.

## Capture a hung run

From a second PowerShell window while `tests.exe` is alive:

```powershell
# Process tree, including live git/sh children and their command lines
Get-CimInstance Win32_Process |
  Where-Object { $_.Name -in @('tests.exe','git.exe','sh.exe','sleep.exe','node.exe') } |
  Select-Object ProcessId,ParentProcessId,Name,CommandLine | Format-List

# CPU and thread count, sampled twice
Get-Process tests | Select-Object Id,CPU,ThreadCount,StartTime
Start-Sleep 10
Get-Process tests | Select-Object Id,CPU,ThreadCount

# Native thread wait states
(Get-Process tests).Threads | Select-Object Id,ThreadState,WaitReason
```

Full dump (Sysinternals ProcDump recommended):

```powershell
procdump64.exe -accepteula -ma (Get-Process tests).Id C:\dumps\tests.dmp
```

Or Task Manager -> Details -> `tests.exe` -> **Create dump file**.

Inspect the dump:

```powershell
windbg -z C:\dumps\tests.dmp -c "!analyze -v; ~*k; q"
```

The main-thread stack should identify the test function and the blocked
primitive: WorkerIo wait, process wait, pipe read, mutex or an idle loop.

Also collect:

```powershell
Copy-Item test.out,test.err C:\dumps\
Get-ComputerInfo | Select-Object WindowsProductName,OsVersion
git rev-parse HEAD
zig version
git --version
```

## Narrowing the suite

Temporarily add a filter to the main `tests` target in `build.zig`
(`setupTests`, the `b.addTest` whose name is `"tests"`):

```zig
.filters = &.{"Workbench: git"},
```

Run `zig build test --summary all` and revert `build.zig` afterwards. If the
Git tests are involved, bisect with these exact names:

- `Workbench: git status bar checkout switches branches and honors sync enablement`
- `Workbench: git status bar sync pulls the upstream and clears behind count`
- `Workbench: git sync warns when the branch might have been rebased`
- `Workbench: git commit dialogs cover smart commit, empty commit and signoff`
- `Workbench: cancelling a running Git operation stops it and clears state`
- `Workbench: git scm integration, shared working files`

If the filtered run passes, bisect the full suite in chunks and collect a dump
from a full-suite hang.

## Resolution

`CreateProcessW` with `bInheritHandles = TRUE` copies every inheritable handle
in the parent, not only the handles installed as the child's stdio. On Windows
a Git child (or a hook it spawned) therefore inherited the build runner's
`--listen` stdout pipe. If that child outlived `tests.exe`, the build runner
never saw EOF on the pipe and kept the `Test` step running after the suite had
finished. This was reproduced with a minimal test that spawns a long-lived
child with `stdin = .ignore`, `stdout = .file`, and `stderr = .file`: the test
finished in 144 ms but `zig build test` waited for the child to exit.

The earlier Git-specific workaround temporarily changed unrelated handle
flags and scanned a bounded range of handle numbers. It did not cover
extension-host, search, or other standard-library spawn calls and was unsafe
under concurrent process creation. It is replaced by
`scripts/patch-zig-windows.zig`, which backports the Windows
`STARTUPINFOEXW` / `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` mechanism into the
pinned SDK's `std.Io.Threaded` implementation. Only requested standard
streams, progress handles and explicitly inherited files/directories appear
in the list. With an empty list, no handles are inherited. The build caches an
isolated copy of the SDK for Windows targets and leaves the installed toolchain
and POSIX targets unchanged. Git and other callers use `std.process.spawn`
normally. `zig build test-processes` exercises the regression on Windows,
including a suspended child that cannot retain an unrelated pipe writer.

If a future hang still shows a live `tests.exe` (rather than only orphaned
children), the teardown-wait hypotheses below remain open; the capture steps
are unchanged.

## Hypotheses

1. An async Git operation leaves a `git.exe` (or shell) child holding the
   stdout/stderr pipes; test teardown cancels the operation and waits for the
   WorkerIo fiber, which never resumes.
2. A Windows process wait or pipe read does not observe child termination, so
   `Repository.destroy()` blocks while awaiting the operation.
3. Defender or slow I/O makes one Git command exceed a test pump deadline. The
   test fails, teardown runs with the operation still pending, and the same
   uninterruptible wait hangs the suite.
4. Runner/environment flake: the same revision previously passed Windows.

The dump's main-thread stack and the live-child process list distinguish 1/2
from 3/4.

## CI hardening

Independently of the root cause, the `Test` step has a bounded
`timeout-minutes: 30`, so a hang fails the job instead of occupying a runner
indefinitely. The Windows matrix entry is restored alongside it.

## Data to return

- The test name and main-thread stack from the dump (or a filtered bisect)
- `test.out` and `test.err`
- Process list with `git.exe` command lines captured while hung
- The dump file
- Whether `add9b919` passes on the same machine
- Runner image, Zig/Git versions and Defender state
