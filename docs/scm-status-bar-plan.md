# SCM status bar: branch checkout, sync and publish

**Status:** implemented on branch `scm-status-bar-checkout-sync`, rebased onto
`main`, validated locally and green in CI on all three platforms. See
[Validation](#validation).

## Goal

Port the status-bar half of `SCMActiveRepositoryController` and the checkout and
sync/publish status bars from upstream, replacing the previous single combined
`workbench.view.scm` entry. The status bar must be driven by the active SCM
provider's command list, the same way upstream reacts to the
`statusBarCommands` observable, and the commands must perform real Git
operations through the native CLI delegate.

## Upstream references (VS Code 1.147.0)

| Upstream | Port |
| --- | --- |
| `vscode/extensions/git/src/statusbar.ts` | `src/extensions/git/src/statusbar.zig` |
| `vscode/extensions/git/src/commands.ts` (`checkout`, `sync`, `publish`) | `src/extensions/git/src/commands.zig` |
| `vscode/extensions/git/src/git.ts` (`getHEADRef`, `getRemotes`, checkout/pull/push) | `src/extensions/git/src/git.zig` |
| `vscode/extensions/git/src/repository.ts` (`statusBarCommands`) | `src/extensions/git/src/repository.zig` |
| `vscode/src/vs/workbench/contrib/scm/browser/activity.ts` (`SCMActiveRepositoryController`) | `src/vs/workbench/contrib/scm/browser/activity.zig` |
| `vscode/extensions/git/src/api/git.d.ts` (`Command.tooltip`, `Remote.isReadOnly`) | `src/vs/editor/common/languages.zig`, `src/vs/workbench/contrib/git/common/gitService.zig` |

## Implemented

### Status-bar model

- `RepositoryState` is a borrowed snapshot of the fields the two status bars
  need: `head`, `remotes`, index/working-tree/untracked counts, merge/rebase
  flags, repository visibility and the branch-protection flag.
- `headLabel`, `syncLabel` and `syncTooltip` are literal ports of the
  `Repository` helpers: detached HEAD uses the tag name when available (and the
  first eight characters of the commit otherwise), `*`/`+`/`!` suffix
  ordering matches upstream, and read-only upstreams get the pull-only labels.
- `CheckoutStatusBar` produces `git.checkout` with the branch/tag/commit glyph
  and tooltip; `SyncStatusBar` produces `git.sync` when an upstream exists and
  `git.publish` otherwise.
- `StatusBarCommands.commands()` returns the upstream ordered list (checkout
  first, sync/publish second) and hides both when the repository is hidden.

### Git CLI layer

- `status()` now reports remotes (`is_read_only` when there is no push URL or
  the URL is `no_push`), `MERGE_HEAD`, `rebase-merge`/`rebase-apply`, and
  resolves a detached HEAD that points at a tag.
- Remotes are read from the config file first, with a
  `git remote --verbose` fallback, via `parseGitRemotes`.
- Added `checkout`, `checkoutRemote`-support (`findTrackingBranch`), `pull`
  and `push`, including `--track`, `--detach`, `--autostash` (Git >= 2.27),
  `--tags`, `-r`, `-u` and `--follow-tags`.

### Commands and workbench wiring

- `git.checkout` opens a `QuickPick` grouped into local branches, remote
  branches and tags according to `git.checkoutType`; `origin/HEAD` is skipped,
  remote refs reuse a local branch that already tracks them, otherwise they are
  checked out with `--track`.
- The picker's `+ Create new branch...`, `+ Create new branch from...` and
  `⏏ Checkout detached...` rows run `git.branch`, `git.branchFrom` and
  `git.checkoutDetached`. The typed filter text becomes the new branch name
  (sanitized like upstream, with `git.branchPrefix`/`git.branchWhitespaceChar`);
  "from" first picks HEAD or a ref; detached mode drops tags and checks out the
  selected commit with `--detach`.
- A checkout that git refuses because the worktree is dirty offers the upstream
  Stash & Checkout, Migrate Changes and Force Checkout choices. Stash uses
  `git stash push -u` (and pops for migrate); Force restores tracked changes and
  deletes untracked files. `git.pullBeforeCheckout` fast-forwards the target
  branch with `git fetch <remote> <upstream>:<branch>` before switching.
- `git.sync` reproduces the upstream `git.confirmSync` prompt, including
  "OK, Don't Show Again" (persists `git.confirmSync=false`), then fetches when
  `git.fetchOnPull` is set, warns when `git log --cherry` suggests the branch
  was rebased (Always Pull / Pull / Don't Pull, honoring
  `git.ignoreRebaseWarning`), pulls the upstream and pushes local commits
  unless the remote is read-only.
- The SCM commit input now runs the upstream smart-commit flow: with no staged
  changes it honors `git.enableSmartCommit` or prompts Yes/Always/Never
  (`git.suggestSmartCommit`), offers "Create Empty Commit" when there is
  nothing to commit, and applies `git.enableCommitSigning` (`-S`) and
  `git.alwaysSignOff` (`--signoff`).
- `git.publish` reuses the existing remote picker and publish flow.
- `git.checkout`, `git.checkoutDetached`, `git.branch`, `git.branchFrom` and
  `git.sync` are registered as visible command-palette actions; `git.publish`
  remains in the remote action group.
- `Command` carries an optional `tooltip`, populated from the extension API
  and from SCM provider commands.
- `TerminalWorkbench` adds checkout actions and renames the shared refresh
  callback to `did_run_operation`; a checkout also refreshes status and
  history.

### SCM activity controller

- Reads `provider.status_bar_commands` and reconciles `status.scm.0`,
  `status.scm.1`, ... in place instead of re-adding entries, so focus and the
  compact location chain survive text updates.
- Follows the active provider's metadata event (`ISCMProvider.on_did_change`),
  which is the port's replacement for the upstream `statusBarCommands`
  observable, and clears entries when the active repository disappears.
- Entry names/tooltips match upstream: `Source Control` plus a generic command
  name when the command carries a string first argument, and
  `<basename> (<provider label>) - <tooltip>` for the tooltip.
- Two arena generations keep already-published strings alive until the next
  successful update. A failed repository rebuild keeps the previous command
  list rather than publishing dangling slices; a failed activity-controller
  update clears the entries instead.
- With more than one visible repository the controller also publishes
  `status.scm.provider` (`▣ <provider>`, `▣*` while pinned) next to
  `status.scm.0`; `scm.setActiveProvider` opens a quick pick with Auto plus the
  visible repositories and pins the chosen one through `ISCMViewService`.
- The default `git.branchProtection` provider (`branchProtection.zig`) is
  ported: protected branch patterns show the `⚿` lock in the checkout status
  entry and in the checkout picker's local-branch rows.

### Documented behavior

- `docs/design.md` describes the implemented status bar, the settings that are
  honored and the remaining gaps.
- `README.md` mentions branch checkout and sync/publish from the status bar.

## Settings honored

| Setting | Behavior |
| --- | --- |
| `git.enableStatusBarSync` | Hides the sync/publish entry (default `true`). |
| `git.checkoutType` | Local/remote/tags selection for the checkout picker (default `local, remote, tags`). |
| `git.branchSortOrder` | Ref ordering in the checkout picker. |
| `git.branchProtection` | Protected branch patterns render the `⚿` lock. |
| `git.commitShortHashLength` | Short hash in the picker descriptions (default 7). |
| `git.confirmSync` | Confirmation before sync (default `true`). |
| `git.rebaseWhenSync` | Passes `-r` to `git pull`. |
| `git.fetchOnPull` | Runs a fetch before pulling. |
| `git.pullTags` | Passes `--tags` to `git pull` (default `true`). |
| `git.autoStash` | Passes `--autostash` to `git pull` when Git supports it. |
| `git.followTagsWhenSync` | Passes `--follow-tags` to `git push`. |
| `git.pullBeforeCheckout` | Fast-forwards the target branch before checkout. |
| `git.ignoreRebaseWarning` | Skips the maybe-rebased sync prompt. |
| `git.branchPrefix` | Prefixes the prompted new branch name. |
| `git.branchWhitespaceChar` | Replacement for invalid branch-name characters. |
| `git.enableCommitSigning` | Passes `-S` to `git commit`. |
| `git.alwaysSignOff` | Passes `--signoff` to `git commit`. |
| `git.enableSmartCommit` | Stages all changes without the Yes/Always/Never prompt. |
| `git.suggestSmartCommit` | Shows the smart-commit prompt when enabled. |
| `git.smartCommitChanges` | Restricts smart commit to tracked changes. |

## Data flow

```text
git status (remotes, MERGE_HEAD, rebase-*, detached tag)
  -> Repository.updateStatusBarCommands()
  -> provider.status_bar_commands            (repository-owned arena generations)
  -> SCMActiveRepositoryController.updateStatusBar()
  -> status.scm.N entries                    (activity-owned arena generations)
  -> click command id (git.checkout / git.sync / git.publish)
  -> CommandContribution -> Commands -> Git CLI
  -> host.did_run_operation -> refresh Git status + reload history
```

Configuration changes that affect `git.enableStatusBarSync` trigger
`Repository.applyConfiguration()`, which rebuilds the command list and fires
the provider metadata event.

## Terminal adaptations

- Codicons are single-cell glyphs: `⎇` branch (with `!`, `+`, `*` suffixes),
  `⌂` tag, `☁` remote, `●` commit, `↻` sync, `⇧` publish, `⚿` lock,
  `◌` loading, `▣` repository (`▣*` pinned), `+` create, `⏏` detached.
- Command arguments and SCM source-control handles are not carried by the
  terminal command contract; both status-bar commands always target the active
  repository.
- The checkout picker keeps its command rows above the filtered refs and marks
  them `alwaysShow`, so a typed branch name remains selectable; upstream moves
  the command rows below the filtered refs instead.
- "Force Checkout" restores tracked changes with `git restore` and deletes
  untracked files without moving them to the OS trash.
- The unsaved-document save prompts of the smart-commit and stash flows are not
  ported: the terminal Git command owns no text documents.
- Blocking Git work is queued per repository and executed on a `WorkerIo`
  backing worker; the status bars render the checkout/commit/sync progress
  states with disabled commands, and the terminal-only `git.cancelOperation`
  command cancels the running process. Upstream runs command handlers
  concurrently and cancels from the progress notification's Cancel button;
  the terminal serializes requests in FIFO order and has no notification
  progress surface.
- There is no extension-host SCM actor; `vscode.git` is replaced by the CLI
  delegate and the mirrored history provider.

## Remaining gaps

- Branch-protection providers contributed through the Git extension API
  (`registerBranchProtectionProvider`): no bridge from the bundled JS Git
  extension into the native workbench exists. Only the settings-driven
  `git.branchProtection` provider and the checkout/status-bar lock are ported;
  the `git.branchProtectionPrompt` commit flow is not.
- Remote source publishers: a repository without remotes produces no
  sync/publish entry instead of the upstream "publish to provider" variant.
  `registerRemoteSourcePublisher` has the same extension-API dependency.
- Unsaved-document save prompts in the smart-commit and stash flows (the
  terminal Git command owns no text documents).

## Tests

- `src/extensions/git/src/statusbar.zig`: checkout title/tooltip/icon matrix
  and the sync/publish command matrix (read-only remotes, no remotes,
  `git.enableStatusBarSync`, hidden repository).
- `src/extensions/git/src/test/git.test.zig`: `parseGitRemotes` cases and an
  integration test for remotes, read-only push URLs, merge/rebase state and
  detached tag resolution.
- `src/tui/workbench.test.zig`: end-to-end status-bar checkout (renders the
  frame, clicks `status.scm.0`, selects `feature`, verifies HEAD), create
  branch from the typed name, detached checkout, dirty-worktree Stash &
  Checkout, sync (clicks `status.scm.1`, verifies the upstream commit is merged
  and `behind` clears), the maybe-rebased prompt, the provider chooser
  (`status.scm.provider` pins Auto or a repository), and the smart/empty
  commit and signoff dialogs.
- `src/vs/workbench/contrib/scm/browser/activity.zig`,
  `src/extensions/git/src/commands.zig` and
  `src/extensions/git/src/branchProtection.zig`: unit coverage for the provider
  entry, `sanitizeBranchName` replacements and the protected-branch matcher.
- `src/tests.zig` imports the new status-bar test module.

## Validation

Validated on macOS after rebasing the branch onto `main`:

```sh
zig build
zig build test --summary all
zig build check-workbench
zig fmt --check src/extensions/git/src/statusbar.zig \
  src/extensions/git/src/commands.zig src/extensions/git/src/git.zig \
  src/extensions/git/src/repository.zig \
  src/vs/workbench/contrib/scm/browser/activity.zig
git diff --check
```

`zig build test --summary all` passes 94/94 build steps with 4660 tests
(4551 passed, 109 skipped). The cancellation test terminates a running
hook-backed commit on POSIX; on Windows it cancels before the Git child
starts, because terminating Git does not deterministically close the
hook's inherited pipes in this harness. The palette snapshot test
(`src/tui/fixtures/workbench-palette.jsonl`) must list the new
`git.checkout`, `git.branchFrom`, `git.sync` and `git.cancelOperation`
entries in registration order.

CI passed on Linux, macOS and Windows for
[run 47005501135](https://github.com/chendesheng/minecode/actions/runs/47005501135),
including the restored Windows native job.
