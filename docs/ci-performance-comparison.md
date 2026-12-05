# Minecode and VS Code CI timings

Measured December 4–5, 2026 (UTC). **Keep all three native suites for the first optimization.** Every sampled Linux and macOS job discarded its Zig cache before upload. Both platforms also built a second executable, in ReleaseFast, for installed-terminal scenarios that took seconds to run. macOS has a separate test execution bottleneck that a warm compile cache cannot remove.

## Time to a result

| Workflow | Sample | Median elapsed | Range |
| --- | ---: | ---: | ---: |
| Minecode CI, push to main | 5 green first attempts | 49m 31s | 27m 50s–52m 03s |
| VS Code Code OSS, pull request | 5 green first attempts | 7m 27s | 6m 59s–8m 28s |
| VS Code Code OSS, merge queue | 5 green first attempts | 13m 34s | 13m 16s–14m 35s |
| VS Code Azure CI, main | 6 completed checks, 1 green | 35m 29s | 33m 25s–40m 23s |

The seven-minute result is real. It measures how quickly a PR author gets feedback on selected checks. The closer comparison for Minecode’s three-platform main workflow is Microsoft’s Azure CI. Its green run took **33m 25s**. Two of Minecode’s five green runs were faster than that. The sample supports a gap in typical feedback time, with considerable variation between Minecode runs.

For GitHub Actions, timings run from workflow creation to its final update and include queueing. Each row uses the five newest successful first attempts returned for that workflow and event at collection. For Azure, timings run from start to completion of the overall `🔁 VS Code (CI)` check mirrored to GitHub. Eighteen recent main commits yielded six finished checks and one in progress. The Azure row includes failures and excludes pre-start queue time. These are elapsed times for individual workflows. Release publishing, other checks, and runner-minute cost are separate. Minecode had only three successful PR runs in the API result, all on November 22, before the current workload.

| Sample | Runs, newest first |
| --- | --- |
| Minecode main | [832](https://github.com/chendesheng/minecode/actions/runs/47431744859), [831](https://github.com/chendesheng/minecode/actions/runs/47423572828), [829](https://github.com/chendesheng/minecode/actions/runs/47406345073), [781](https://github.com/chendesheng/minecode/actions/runs/47328977274), [777](https://github.com/chendesheng/minecode/actions/runs/47308071350) |
| VS Code PR | [89196](https://github.com/microsoft/vscode/actions/runs/47459451247), [89189](https://github.com/microsoft/vscode/actions/runs/47458650813), [89181](https://github.com/microsoft/vscode/actions/runs/47457172039), [89168](https://github.com/microsoft/vscode/actions/runs/47454171959), [89166](https://github.com/microsoft/vscode/actions/runs/47453852596) |
| VS Code merge queue | [89198](https://github.com/microsoft/vscode/actions/runs/47468336817), [89197](https://github.com/microsoft/vscode/actions/runs/47461798421), [89195](https://github.com/microsoft/vscode/actions/runs/47459159466), [89193](https://github.com/microsoft/vscode/actions/runs/47459155311), [89184](https://github.com/microsoft/vscode/actions/runs/47457679309) |
| VS Code Azure main | 507150, 507146, 507139, 507116, 507112 (green), 507102. [Latest completed check](https://github.com/microsoft/vscode/commit/ec32a0c5dc71afc3675562ea111716d85375c1f8/checks) · [Green check](https://github.com/microsoft/vscode/commit/104a5494818ac563314eabc59212235439dfeb24/checks) |

## How Microsoft splits platform coverage

- **PRs to main** run change detection, then Ripple plans affected unit and integration files. Eligible Linux checks fan out across Electron, Node, browser, remote, extension host and three smoke shards. Windows runs the selected Electron, Node and browser unit jobs early to catch issues such as path handling. macOS PR jobs are disabled. A planning failure falls back to broader testing. In PR run 89196, 18 jobs succeeded and the gate finished in 7m 13s. [Workflow at the inspected revision](https://github.com/microsoft/vscode/blob/ec32a0c5dc71afc3675562ea111716d85375c1f8/.github/workflows/pr.yml) · [Observed PR jobs](https://github.com/microsoft/vscode/actions/runs/47459451247)
- **The merge queue and PRs to release branches** enable the additional affected Windows integration and smoke jobs. Microsoft uses separate eight-core Linux and Windows runner pools for this work. Prepared workspace images supply dependencies and tools such as Electron and Playwright. Individual test jobs can still transpile the client and extensions. Their speed comes from selection, prepared environments and parallel capacity. [Linux job definitions](https://github.com/microsoft/vscode/blob/ec32a0c5dc71afc3675562ea111716d85375c1f8/.github/workflows/pr-linux-test.yml) · [Windows job definitions](https://github.com/microsoft/vscode/blob/ec32a0c5dc71afc3675562ea111716d85375c1f8/.github/workflows/pr-win32-test.yml)
- **Main receives native coverage on all three systems.** Azure build 507150 reported Linux x64, Windows x64 and macOS ARM64 jobs for unit, integration, smoke and browser/remote testing. Its macOS browser/remote job failed while its Linux and Windows counterparts passed. Deferring a platform changes when its failures become visible. [Mirrored main checks](https://github.com/microsoft/vscode/commit/ec32a0c5dc71afc3675562ea111716d85375c1f8/checks) · [Platform build templates](https://github.com/microsoft/vscode/blob/ec32a0c5dc71afc3675562ea111716d85375c1f8/build/azure-pipelines/product-build-template.yml)

## Where Minecode spends the time

Median wall time across the five green main runs. The native jobs run in parallel. Steps within a job run in sequence. Columns have independent medians and omit setup. macOS finished last in four runs, Linux in one. Benchmarks and cassette jobs ran alongside them. [CI workflow](../.github/workflows/ci.yml)

| Native job | Whole job | Debug build | Optimized WorkerIo | Extension-host E2E | Zig full suite | Installed TUI |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Linux | 21m 18s | 3m 06s | 1m 52s | 58s | 2m 16s | 11m 51s |
| macOS | 46m 44s | 6m 21s | 3m 47s | 4m 12s | 13m 29s | 14m 13s |
| Windows | 22m 31s | 9m 25s | — | 3m 12s | 7m 47s | — |

**The compiler cache was effectively empty across runs.** In all five runs on each POSIX platform, the setup action logged that the cache exceeded its 2 GiB limit and cleared it. At cleanup Linux held 5.22–5.26 GiB and macOS held 2.47 GiB. The ten archives uploaded were 187–193 **bytes**. In run 832 the following distinction is visible in both logs: the Zig toolchain download hit a multi-megabyte cache, while the build-cache restore contained just 190 bytes on Linux and 193 bytes on macOS. Within-job reuse still works. Windows deliberately disables build-cache restore because earlier manifests referenced missing objects. [Linux log](https://github.com/chendesheng/minecode/actions/runs/47431744859/job/145386514842) · [macOS log](https://github.com/chendesheng/minecode/actions/runs/47431744859/job/145386514911) · [Cache action and size units](https://github.com/mlugg/setup-zig/blob/d1434d08867e3ee9daa34448df10607b98908d29/README.md)

**The installed TUI step is mostly a release build.** After the Debug application and tests, `install.sh --local` invokes `zig build -Doptimize=ReleaseFast` and copies the install tree. Across the five runs, the median interval from its build announcement to completed installation was **11m 33s on Linux** and **13m 35s on macOS**. From installation to the last passing PTY scenario took **12–15s on Linux** and **17–26s on macOS**. These log intervals include copying and launcher setup. In run 832 all 17 scenarios passed on both platforms. [Local installer](../scripts/install.sh) · [Linux log](https://github.com/chendesheng/minecode/actions/runs/47431744859/job/145386514842) · [macOS log](https://github.com/chendesheng/minecode/actions/runs/47431744859/job/145386514911)

**Inside the Zig full suite, execution matters too.** The layer binaries compile and run independently, so adding the durations in Zig’s summary would double-count parallel work. The following are Zig’s rounded timings for the TUI layer in run 832. Across all five macOS runs that binary spent **7–9 minutes executing**. The logs identify the binary but do not attribute that time to individual tests. [Layer definitions](../build.zig) · [TUI test root](../src/tui_tests.zig)

| Run 832 | Compile TUI binary | Execute TUI tests | Whole Zig full-suite step |
| --- | ---: | ---: | ---: |
| [Linux](https://github.com/chendesheng/minecode/actions/runs/47431744859/job/145386514842) | 38s | ~2m | 3m 43s |
| [macOS](https://github.com/chendesheng/minecode/actions/runs/47431744859/job/145386514911) | ~1m | ~7m | 9m 42s |
| [Windows](https://github.com/chendesheng/minecode/actions/runs/47431744859/job/145386514655) | ~3m | ~2m | 6m 15s |


### Local macOS profile of the TUI suite

On macOS, `zig build test` and `zig build test-tui` run the Debug TUI suite with allocation stack history disabled. The runner still reports leaks and checks for writes after free. For the allocation and free call sites, rerun the failing test with `zig build test-tui -Dtui-alloc-traces=true -Dtest-filter='part of the test name'`. This restores the SDK allocator's default stack history and preserves Debug symbols.

On an Apple M1 Pro running macOS 26.6.2, the Debug TUI test binary from commit `2d4f4dc1` took **6m32s** to execute. The test process used **370s of CPU**. Two main-thread samples taken at different points in the suite found Zig 0.17.1's `SafeAllocator.captureStackTrace` in 1,535 of 1,781 samples and 1,137 of 1,337 samples. The stacks passed through the macOS Mach-O/DWARF unwinder during allocation and deallocation. In the first sample, opening an editor and parsing a TextMate grammar repeatedly reached that path.

For comparison, a temporary copy of Zig's default test runner set only `stack_trace_frames = 0` on `std.testing.allocator_instance`. Both Debug binaries ran all 2,339 cases in the same order through Zig's test protocol, sequentially on the same machine with compilation excluded. Leak detection and write-after-free checks remained enabled. Every individual outcome matched, with 2,253 passes and 86 skips. A failing allocator check would lose the recorded allocation/free call sites in the comparison configuration.

| Local measurement | Default allocator traces | Allocation traces disabled |
|---|---:|---:|
| Full TUI binary, elapsed | 391.7s | 53.5s |
| Test process CPU, summed across cases | 369.8s | 31.8s |
| Child process CPU, summed across cases | 10.2s | 10.2s |
| 313 cases in `tui/workbench.test.zig`, elapsed | 354.9s | 46.5s |
| Directional editor split case, elapsed | 2.91s | 0.22s |
| Search typing/debounce case, elapsed | 2.13s | 1.37s |

The local change saved **5m38s (86%)**. Real waits were visible in the search typing test, which consumed 0.88s of test-process CPU in its original 2.13s. The hosted run reported about nine minutes executing the same macOS TUI suite. GitHub's log reports layer totals, so the per-test breakdown and the measured speedup apply to the local Mac. [macOS CI job](https://github.com/chendesheng/minecode/actions/runs/47510068595/job/145643073140)

**Why Linux can capture the same traces faster.** In run `47510068595`, both jobs used Zig 0.17.1 and the same Debug test command. Linux x64 reported 2,252 TUI passes and 86 skips in about one minute. macOS arm64 reported 2,253 passes and 86 skips in about nine minutes. In that Zig version, `std/debug/SelfInfo/Elf.zig` keeps 2,048 entries keyed by instruction address. When an allocation revisits the same call site, the Linux unwinder can reuse the rules for finding the caller's frame. In `std/debug/SelfInfo/MachO.zig`, the arm64 path looks up the unwind encoding for each frame, and the DWARF branch computes the rules again. The local Mac samples show that branch parsing frame records and evaluating instructions during allocator tracing. Repeated allocations from the same editor and grammar code make reuse valuable. The Linux CI log gives the suite duration only, so the cache hit rate and its share of the cross-platform gap remain unmeasured. [CI run](https://github.com/chendesheng/minecode/actions/runs/47510068595)

**Windows uses the native x64 stack walker.** The same run recorded 2,235 TUI passes and 103 skips in about one minute on Windows. Allocation tracing is enabled there too. In Zig 0.17.1, `std/debug/SelfInfo/Windows.zig` calls `RtlLookupFunctionEntry` to locate the current function’s unwind record and `RtlVirtualUnwind` to recover its caller. This avoids the repeated DWARF rule decoding seen in the Mac profile. The Windows CI log gives the suite duration only, so the exact cost of allocation tracing on Windows is unmeasured. [CI run](https://github.com/chendesheng/minecode/actions/runs/47510068595) · [Windows unwind API](https://learn.microsoft.com/en-us/windows/win32/api/winnt/nf-winnt-rtlvirtualunwind)

### Parallel cases in the six main test layers

On Linux, macOS and Windows, `zig build test` and the six `test-<layer>` targets discover individual cases from each compiled binary. A free worker picks up the next case, including cases from the same file. Each worker process has its own Zig test allocator, I/O and process globals. Concurrent cases still share the filesystem and other external resources, so fixtures should use unique temporary directories.

The six layers share a budget for concurrently executing cases. The local default is the available logical CPU count minus one, with a minimum of one. The CI workflow passes the runner's full logical CPU count. For this public repository, GitHub lists four vCPUs on the standard Ubuntu and Windows runners and three on Apple Silicon macOS. Cross-process locks in the Zig build cache share the available slots among layer binaries and are released by the OS if a process exits. [GitHub runner specifications](https://docs.github.com/en/actions/reference/runners/github-hosted-runners#standard-github-hosted-runners-for-public-repositories)

Use `zig build test -Dtest-workers=4` to cap the six layers at four concurrent cases, or `-Dtest-workers=1` for serial case execution. Zig's `-j` controls independent build steps, including compilation and other test binaries. The worker option is a runtime argument and reuses the same compiled tests. The simple compiler backend and fuzz execution use the SDK's serial runner.

The build reports cases in discovery order. Use `-Dtest-case-timeout-ms=120000` to bound each case from the instant its worker starts it. Windows CI applies this limit alongside Zig's existing two-minute timeout, which watches the case currently being reported. A worker crash fails the active case and a fresh worker can pick up the next case.

In a local macOS comparison with allocation traces off, the same 2,355 TUI cases took **57.3s** in one process and **29.4s** in two, with every individual outcome matching (2,269 passes and 86 skips). This comparison excludes compilation. One source file accounted for 49.8s of the serial run, which is why the queue distributes individual cases.

The native concurrency fixture also passed on a Dell under Windows and Debian WSL. In that fixture, the first case waits for the third while another worker finishes the second and picks up the third. A separate Mac check ran two suites of twelve cases against the same three-worker limit. All 24 cases completed and the measured peak was three active cases across both suites.

On a ten-logical-CPU Mac, the full local build passed with both three and ten shared workers (136 build steps succeeded, 9,376 tests passed, 123 skipped in each run). The TUI layer took **30s with three workers** and **12s with ten** while competing with other build steps. These are layer durations on the same Mac. The hosted workflow logs the detected worker count so future runs can compare end-to-end CI times.

## What to change first

1. **Trial a usable POSIX compiler cache with coverage held constant.** Try `cache-size-limit: 8192` on Linux and `4096` on macOS in the native job. These are starting values in MiB based on the observed working sets. Compare a cold run, an unchanged-SHA rerun and a representative source edit on the same runner image. Record archive bytes, restore/save time, Zig compile cache hits, full-job wall time and repository cache eviction. A large archive is worthwhile only if transfer costs less than the compilation it saves. Keep Windows clean during this experiment. For Windows, separately time Debug code generation with the existing `-Dfast-dev` option against normal Debug on the same SHA. It drops debug information, unwind tables and error tracing, so retain a normal Debug diagnostic path. [Cache option](https://github.com/mlugg/setup-zig/blob/d1434d08867e3ee9daa34448df10607b98908d29/README.md) · [Existing build measurements](build-performance-plan.md)
2. **Keep the PTY scenarios and give them a previously built installation.** For everyday CI, stage the existing native Debug output, host, built-ins and launcher in the install layout and run the same scripts against it. Keep a real `--local` ReleaseFast install and scenario run on installer/build changes and on a periodic full run. If ReleaseFast behavior must gate every change, build that configuration once per OS and share the exact output with the installer and tests. The separate main release workflow has different gallery, static-link, CPU and version settings, and PRs have no matching release run. Its archive needs a compatibility check before reuse. In a replay of the five timings, subtracting only the POSIX build-to-install intervals and keeping every other job finish time fixed shortens the workflow by **7m 30s–15m 10s**. This is an upper bound for this change alone. Staging costs time, and a working cache would change the baseline. [Installer](../scripts/install.sh) · [PTY driver](../scripts/e2e/run.py) · [Release matrix](../.github/workflows/release.yml)
3. **Time individual macOS TUI tests before moving coverage.** Use the existing `test-tui` target on a macOS runner and collect per-test timings on the same revision. Look first for repeated environment setup and waits in the slowest cases. If individual suites can run independently, compare sharding against the extra build and runner cost. Merely shortening the test list leaves the product builds in place.
4. **If faster feedback is still needed, select whole jobs or layer binaries by change.** Start with an allowlist for prose-only pushes, evaluated over the full push or PR diff. Leave fixtures, generated inputs, workflow and build files out of that allowlist. This helps direct pushes to main as well as PRs. Of the latest 40 main pushes at sampling, 34 CI runs were cancelled, three succeeded, two failed and one was running. A PR-only policy would miss much of this workload.

For a later coverage trial, keep the full Linux suite on code changes. Pure editor-core changes are candidates for Linux-only execution after checking their dependency closure. Keep native filesystem, watcher, process, path/URI, terminal, extension-host and executable-loading tests on the platforms they exercise. Changes to shared I/O, dependencies, build configuration or unclassified paths should trigger the full matrix. A recent run passed Linux and macOS while Windows failed four Markdown language-service tests involving files and references; a rule that classified all Markdown or workbench code as portable would have missed them. Run the selection in parallel with full coverage until the omitted jobs have been checked for unique failures. Preserve a scheduled and pre-release full matrix if selective gating is adopted. [Windows-only failures](https://github.com/chendesheng/minecode/actions/runs/47454929192/job/145466050626) · [Earlier Windows process-handle regression](windows-ci-test-hang.md)

## Native CI cache verification

Commit `a4e86507` raised the native Linux and macOS limits. On the first run, both platforms passed the same full suites and saved usable-sized archives. GitHub reports the following compressed transfer sizes. Windows kept its existing `use-cache: false` setting after earlier restores referenced missing `maker.exe` and `compiler_rt.lib` objects. The Windows compiler download hit its separate cache. Its full suite failed the threaded TextMate tokenization test on this run. [CI change](https://github.com/chendesheng/minecode/commit/a4e86507a3932d47ae9c2aabdbafbc2710575f59) · [Windows job](https://github.com/chendesheng/minecode/actions/runs/47470834452/job/145518858504)

| Platform | Runner directory limit | Build cache restored | Build cache uploaded |
| --- | ---: | ---: | ---: |
| [Linux](https://github.com/chendesheng/minecode/actions/runs/47470834452/job/145518858263) | 8 GiB | 187 bytes | 870,435,860 bytes (830 MiB) |
| [macOS](https://github.com/chendesheng/minecode/actions/runs/47470834452/job/145518858215) | 4 GiB | 192 bytes | 680,679,377 bytes (649 MiB) |

The next measured run restored both archives in full. Its warm working directories reached 10,962,010,446 bytes on Linux and 4,551,373,161 bytes on macOS. Both exceeded the new thresholds, so the action uploaded 190 and 191 bytes respectively. On Windows a fresh cache key enabled native caching again. All 118 test steps succeeded, and the runner uploaded 719,593,266 bytes (686 MiB) from a 3,155,589,822-byte directory. A newer push canceled the overall workflow. [Linux](https://github.com/chendesheng/minecode/actions/runs/47476231866/job/145536338040) · [macOS](https://github.com/chendesheng/minecode/actions/runs/47476231866/job/145536337983) · [Windows](https://github.com/chendesheng/minecode/actions/runs/47476231866/job/145536338189)

Commit `5b9e123f` moved all three native build caches to `actions/cache`. The first successful build for a given platform, runner image, Zig version and set of package build files supplies the archive. Later runs restore the same archive and compile changed inputs locally. Exact hits skip the upload. A key change starts a fresh build, which prevents a warm build's accumulated output from becoming the next archive. [CI change](https://github.com/chendesheng/minecode/commit/5b9e123f713cb143d8c688d1f9fe3818b48e68d7)

### Same-commit cold and warm timings

The first attempt at `5b9e123f` passed all eight jobs. GitHub retained native archives of 864,387,530 bytes on Linux, 720,611,391 on Windows and 672,633,889 on macOS. The second attempt used the same source and workflow. Job durations include checkout, dependencies, builds, tests and cache transfers. One pair per platform can show what happened on these runners. It cannot isolate the effect of caching from runner speed or network variability. [Cold run](https://github.com/chendesheng/minecode/actions/runs/47478255051/attempts/1) · [Warm run](https://github.com/chendesheng/minecode/actions/runs/47478255051/attempts/2)

| Platform and step | Cold | Warm |
| --- | ---: | ---: |
| Linux native job | 19m 03s | 21m 25s |
| Linux Debug build | 2m 36s | 3m 06s |
| Linux full Zig test step | 2m 06s | 2m 09s |
| Linux installed TUI workflows | 10m 42s | 11m 00s |
| Windows native job | 23m 42s | 20m 55s |
| Windows Debug build | 9m 20s | 8m 15s |
| Windows full Zig test step | 9m 07s | 7m 11s |
| macOS native job | 44m 26s | 43m 32s |
| macOS Debug build | 6m 51s | 4m 57s |
| macOS full Zig test step | 12m 21s | 14m 15s |
| macOS installed TUI workflows | 16m 07s | 13m 25s |

On warm Linux, `install.sh --local` took **10m 38s** from announcing its ReleaseFast build to installing the application. The last terminal scenario passed **15s** later. The cold equivalents were **10m 22s** and **14s**. The 2m 22s difference in total jobs was spread across steps. Cache restore added 32s and skipping upload saved 9s. The Debug build took 30s longer, ripgrep installation 22s longer, the installed TUI step 18s longer and submodule checkout 13s longer. Both attempts passed the full Linux suite. Zig reported the native libraries as cached during the warm test step but compiled multiple test executables. The installer log does not break down its ReleaseFast time by artifact. [Cold Linux](https://github.com/chendesheng/minecode/actions/runs/47478255051/job/145543150160) · [Warm Linux](https://github.com/chendesheng/minecode/actions/runs/47478255051/job/145555800305)

Windows restored its 687 MiB archive in a 25s cache step. The warm job passed all 118 Zig test steps and skipped the cache upload on the exact hit. [Cold Windows](https://github.com/chendesheng/minecode/actions/runs/47478255051/job/145543150232) · [Warm Windows](https://github.com/chendesheng/minecode/actions/runs/47478255051/job/145555800351)

All three warm native jobs passed and skipped the cache upload. macOS was the longest job on both attempts. The warm workflow as a whole failed two separate performance checks. TextMate's two CSS line-tokenization measurements exceeded their baseline by 88–89%, and two retained-row UI measurements exceeded theirs by 85%. Both jobs have their own cache configuration and passed on the first attempt. [Warm macOS](https://github.com/chendesheng/minecode/actions/runs/47478255051/job/145555800258) · [TextMate benchmark](https://github.com/chendesheng/minecode/actions/runs/47478255051/job/145555800311) · [UI benchmark](https://github.com/chendesheng/minecode/actions/runs/47478255051/job/145555800472)

### Reusing the Debug binary for terminal E2E

Commit `e622ebf2` stages the executable from the native Debug build with each fixture’s runtime assets. The Linux and macOS jobs each passed the same 17 slim-package scenarios and the offline TypeScript test. Compared with the preceding warm run, the Linux terminal step went from **11m 00s to 29s** and the macOS step went from **13m 25s to 1m 04s**. The complete native jobs took **10m 18s** and **27m 41s**, respectively. GitHub release publication continues to build its own optimized packages. [Linux job](https://github.com/chendesheng/minecode/actions/runs/47488463888/job/145575480034) · [macOS job](https://github.com/chendesheng/minecode/actions/runs/47488463888/job/145575480160)

### Windows text-search timeout on the Debug E2E commit

The first Windows attempt at `e622ebf2` timed out in `TextSearch: filtered exclude exceptions do not consume the limit`. The unchanged retry passed the entire workbench suite in 20 seconds. CI had installed ripgrep 16.0.0 through Chocolatey 2.7.5. [Failure](https://github.com/chendesheng/minecode/actions/runs/47488463888/job/145575480147) · [Retry](https://github.com/chendesheng/minecode/actions/runs/47488463888/job/145583253153)

On a separate Windows machine, the exact filtered Zig test from that revision passed 75 consecutive times using the real `rg.exe`. With a Chocolatey launcher generated for the same executable, the original test stalled. A traced run reached the one-result limit, returned from cancellation, and was still blocked at the stderr reader’s thread join after 125 seconds. The test thread was waiting for the search worker to terminate. A process snapshot still showed the real ripgrep process after its launcher had exited. The original CI run did not record thread stacks. [Result-limit cancellation](https://github.com/chendesheng/minecode/blob/e622ebf2/src/vs/workbench/services/search/common/searchService.zig#L265-L276) · [Worker shutdown order](https://github.com/chendesheng/minecode/blob/e622ebf2/src/vs/workbench/services/search/node/textSearchWorker.zig#L405-L444)

The worker had stopped reading stdout but kept its read handle open until after joining stderr. A separate pipe test on Windows confirmed that killing the launcher while ripgrep was still producing output left stderr open. Closing the stdout reader let ripgrep exit and the stderr reader finish. In a temporary build, moving `stdout.close(self.io)` immediately before the stderr join made the exact test pass **300/300** times (200 through the launcher and 100 direct, including concurrent runs). This was a diagnostic build only.

A separate Windows microbenchmark measured the cost of grouping a search process for cancellation. After 20 warm-up pairs, it ran 300 pairs of direct `rg.exe --version` launches, alternating which variant ran first. Mean launch-to-exit time was 20.06 ms for a plain launch and 20.12 ms with a fresh Job Object assigned at process creation and closed after exit. The observed difference was 0.06 ms (0.3%). The benchmark covered process startup and teardown on one machine. Full searches, Chocolatey launcher overhead and cancellation latency were outside its scope. [Windows Job Objects](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects)

Git for Windows exhibited the same launcher behavior on the test machine. A read-only invocation of `git hash-object --stdin` through `Git\cmd\git.exe` started `Git\mingw64\bin\git.exe`. Terminating the launcher left the child running until the test closed stdin. Minecode's Git cancellation path calls `NtTerminateProcess` on the registered child handle and its command runner reads both output pipes. This experiment verified the process lifetime independently of Minecode. The CI timeout above occurred in ripgrep text search. [Git for Windows wrapper](https://gitforwindows.org/git-wrapper.html) · [Minecode Git cancellation](../src/extensions/git/src/git.zig#L221-L231)

With Minecode's shared Windows Job Object in place, the original filtered text-search test passed 25 consecutive runs through a Chocolatey 2.7.5 ShimGen launcher for ripgrep 16.0.0 on Dell. The stdout/stderr shutdown order was unchanged in these runs. The native process suite also confirmed that cancellation terminated the launcher and its descendants. The ConPTY shell test and Git status/readRef integration test passed on the same machine. These measurements used local Windows binaries built from the working tree.

## Local disk usage and build changes

GitHub's default 10 GB eviction limit covers all stored Actions cache entries in one repository, across OSes, workflows and branches. The proposed 8 GiB and 4 GiB values govern the uncompressed cache directories on individual CI runners. Local developer caches occupy the developer's disk independently. Raising the action's thresholds helps preserve CI work and does nothing to reduce local build output. [GitHub cache limits](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching#usage-limits-and-eviction-policy)

On December 5, the macOS checkout held **4.30 GiB** in the root `.zig-cache` and **2.28 GiB** in `ui/.zig-cache`. The corresponding build caches across all eight registered worktrees totaled **8.74 GiB**, including the main checkout. The active Zig installation reported a separate **275 MiB** user-wide cache. These are accumulated local builds measured with `du`. The host had 22 GiB available. A fresh CI build has a different mix of artifacts.

Of the files in `ui/.zig-cache`, 741 nonempty regular files had a byte-identical counterpart in the root cache, totaling **19.8 MiB** or **0.85%** of the standalone cache's logical file size. The comparison matched files by size and SHA-256 regardless of name. Both builds compile UI source, but most stored bytes belong to different outputs. This snapshot does not measure the hit rate of future builds using a shared cache.

| Local evidence | Change to consider |
| --- | --- |
| The original build created a second binary for the same layer and filter. One cached focused executable and its object totaled **200 MiB**. | The full suite and each per-layer target now share the layer's compile and run steps. This also gives `test` and `test-tui` the same macOS allocator configuration. [Layer registration](../build.zig) |
| Standalone UI tests depend on the examples and gallery. Example and gallery executables and their Zig objects accounted for **1,414 MiB** of accumulated logical file sizes under the UI object cache. Multiple versions were present. | Expose a unit-test-only target that runs the UI and wrap-example tests. Keep the existing full target for example compilation and link checks. Alternatively, expose the existing root UI unit-test artifact through a named step so developers working from the root can reuse it. [Standalone UI build](../ui/build.zig) · [Root UI test registration](../build.zig) |
| The largest local application object was **151.8 MiB**, including **109.8 MiB** of Mach-O DWARF sections measured with `otool -l`. The largest TUI test object contained **49.3 MiB** of DWARF in **129.1 MiB**. | For routine edits use the existing `zig build check` or `zig build check-tests`. When running tests, use a consistent local profile such as `zig build test-tui -Dstrip` if source-line debugging is unnecessary. Switching profiles also creates distinct artifacts. These section sizes describe two objects and cannot predict savings for an entire cache. [Build options and measurements](build-performance-plan.md) |
| The two optimized POSIX WorkerIo builds use the entire UI test root and its native image dependencies. The test names containing `WorkerIo` include messaging tests as well as the fiber tests. | Give the optimized runs a minimal runtime test root and module wiring. Preserve both optimization modes, the target register reservations, libc, and the selected tests in both files. Compare names, outcomes and fresh cache bytes against the current target before adopting it. [UI build](../ui/build.zig) · [Fiber tests](../ui/tests/worker_io.zig) · [Messaging tests](../ui/tests/message_channel.zig) |

The first two changes address duplicate or incidental local outputs while preserving full test coverage. They reduce future growth. Previous source revisions and compiler profiles can still occupy several GiB. For immediate recovery, the root and standalone UI build caches are disposable once builds using them have stopped. Their next build will be cold. Keep the fetched packages in `zig-pkg/`, sources and submodules. After the root package commands were verified, the old 2.28 GiB UI cache in this checkout was removed.

### Ghostty's Zig package builds

At revision `98075654`, Ghostty declares local packages under `pkg/` in its root manifest and exposes library work through root steps such as `zig build test-lib-vt`. It also builds standalone consumers from their own directories. Its macOS example job sets `ZIG_LOCAL_CACHE_DIR` and `ZIG_GLOBAL_CACHE_DIR` to absolute runner paths, then runs `zig build` from `example/zig-vt`. An independent example can therefore exercise its own build file while using the job's cache. [Root build](https://github.com/ghostty-org/ghostty/blob/9807565491241b825ac3c01b2dce4d89bea3d8d9/build.zig#L75-L88) · [Local dependencies](https://github.com/ghostty-org/ghostty/blob/9807565491241b825ac3c01b2dce4d89bea3d8d9/build.zig.zon#L129-L144) · [macOS example job](https://github.com/ghostty-org/ghostty/blob/9807565491241b825ac3c01b2dce4d89bea3d8d9/.github/workflows/test.yml#L275-L311)

Ghostty also sets `cache-size-limit: 8192` on its Windows libghostty-vt job. Its workflow records that successive builds exceeded the default and the following run received an empty archive. Its checked-in local dev shell has no corresponding Zig cache override. [Windows cache configuration](https://github.com/ghostty-org/ghostty/blob/9807565491241b825ac3c01b2dce4d89bea3d8d9/.github/workflows/test.yml#L1494-L1505) · [Local dev shell](https://github.com/ghostty-org/ghostty/blob/9807565491241b825ac3c01b2dce4d89bea3d8d9/nix/devShell.nix)

Minecode's root commands now expose the UI, TextMate and minimist package steps in one build graph. `zig build ui-examples` runs the same interactive gallery as the standalone package command. A direct `zig build` from a package directory still follows Zig's usual cache rules. [Building and testing](usage.md#building-and-testing)
