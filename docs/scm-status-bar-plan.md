# SCM status bar: branch checkout, sync and publish

**Status:** implemented on branch `scm-status-bar-checkout-sync`, rebased onto
`main` and validated locally. See [Validation](#validation).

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
- `git.sync` reproduces the upstream `git.confirmSync` prompt, including
  "OK, Don't Show Again" (persists `git.confirmSync=false`), then pulls the
  upstream and pushes local commits unless the remote is read-only.
- `git.publish` reuses the existing remote picker and publish flow.
- `git.checkout` and `git.sync` are registered as visible command-palette
  actions; `git.publish` remains in the remote action group.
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
| `git.commitShortHashLength` | Short hash in the picker descriptions (default 7). |
| `git.confirmSync` | Confirmation before sync (default `true`). |
| `git.rebaseWhenSync` | Passes `-r` to `git pull`. |
| `git.fetchOnPull` | Runs a fetch before pulling. |
| `git.pullTags` | Passes `--tags` to `git pull` (default `true`). |
| `git.autoStash` | Passes `--autostash` to `git pull` when Git supports it. |
| `git.followTagsWhenSync` | Passes `--follow-tags` to `git push`. |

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
  `◌` loading.
- Command arguments and SCM source-control handles are not carried by the
  terminal command contract; both status-bar commands always target the active
  repository.
- Git operations are synchronous, so operation-progress states, spinners,
  disabled-during-operation states and cancellation are not represented.
- There is no extension-host SCM actor; `vscode.git` is replaced by the CLI
  delegate and the mirrored history provider.

## Remaining gaps

- Branch-protection providers: `is_branch_protected` is carried through the
  snapshot but is always `false`.
- Remote source publishers: a repository without remotes produces no
  sync/publish entry instead of the upstream "publish to provider" variant.
- Multi-repository provider chooser (`status.scm.provider`,
  `scm.setActiveProvider`); commands always target the active repository.
- Checkout's "Create new branch" and "Checkout detached" picker items.
- Dirty-worktree checkout recovery (stash/migrate/force), `git.pullBeforeCheckout`
  and the maybe-rebased warning.
- Queued operation manager, progress reporting and cancellation.
- Branch protection prompts and the remaining smart-commit/signing dialogs.

## Tests

- `src/extensions/git/src/statusbar.zig`: checkout title/tooltip/icon matrix
  and the sync/publish command matrix (read-only remotes, no remotes,
  `git.enableStatusBarSync`, hidden repository).
- `src/extensions/git/src/test/git.test.zig`: `parseGitRemotes` cases and an
  integration test for remotes, read-only push URLs, merge/rebase state and
  detached tag resolution.
- `src/tui/workbench.test.zig`: end-to-end status-bar checkout (renders the
  frame, clicks `status.scm.0`, selects `feature`, verifies HEAD) and sync
  (clicks `status.scm.1`, verifies the upstream commit is merged and `behind`
  clears).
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

`zig build test --summary all` passes 94/94 build steps with 4421 tests
(4313 passed, 108 skipped). The palette snapshot test
(`src/tui/fixtures/workbench-palette.jsonl`) must list the new `git.checkout`
and `git.sync` entries in registration order. CI must still pass on Linux,
macOS and Windows.
