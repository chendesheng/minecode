---
name: worktree-reintegrate
description: Land a linked worktree's branch on main and clean up — rebase, check, push, watch CI, fast-forward main, delete branch and worktree.
whenToUse: Use when work in a worktree or side branch is done and the user asks to reintegrate, land, or push it, make CI pass, or delete the branch and worktree.
---

# Reintegrate a worktree

Land the branch on `main` in the primary checkout, push, prove CI green, then
delete branch and worktree. Cleanup is last so a red run can still be fixed on
the branch.

## 1. Identify

```sh
WT=$(git rev-parse --show-toplevel); BR=$(git branch --show-current)
MAIN=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
```

Detached HEAD (`BR` empty): `git switch -c <kebab-name>` first. `WT == MAIN`
means you are already in the primary checkout: skip step 7's worktree removal.
Never delete `main`, `benchmark-baseline` or `ci/windows-debug`.

## 2. Commit

```sh
git -C "$WT" status --short                  # must be empty
git -C "$WT" log --oneline origin/main..HEAD
```

Commit leftovers atomically, staging explicit paths (never `git add -A`). Stop
if the diff holds changes you did not make, build caches (`b/ h/ o/ z/`), or
submodule pin bumps.

## 3. Rebase

```sh
git -C "$WT" fetch origin
git -C "$WT" rebase origin/main
```

Keep history linear; resolve conflicts and `--continue`, abort if a product
decision is needed. No force-push yet.

## 4. Preflight

```sh
git -C "$WT" diff --check
files=$(git -C "$WT" diff --name-only --diff-filter=AM origin/main -- '*.zig')
[ -n "$files" ] && zig fmt --check $files
zig build
```

Port/workbench/UI changes: also `zig build test --summary all` and
`zig build check-workbench` (AGENTS.md). Never push a change known to fail here.

## 5. Push and watch CI

```sh
git -C "$WT" push -u origin "$BR"   # rebased? push --force-with-lease, never main
SHA=$(git -C "$WT" rev-parse HEAD)
gh run list --commit "$SHA" --json databaseId,name,status,conclusion \
  --jq '.[] | [.databaseId, .name, .status, .conclusion] | @tsv'
gh run watch <databaseId> --exit-status
```

`CI` (Linux/macOS/Windows) and `aarch64 musl build` run on every push, plus
`installer` when `scripts/install.sh` changes; expect ~15–30 min. Green means
every run for `SHA` is `success` (`cancelled` = superseded push). On failure:
`gh run view <id> --log-failed`, fix in the worktree, push, repeat. Rerun
(`gh run rerun <id> --failed`) only for genuine environment failures.

## 6. Land on main

```sh
git -C "$MAIN" status --short   # clean and on main; otherwise stop, don't stash
git -C "$MAIN" switch main
git -C "$MAIN" pull --ff-only origin main
git -C "$MAIN" merge --ff-only "$BR"
git -C "$MAIN" push origin main
```

Repeat the step 5 check on the new main SHA (also triggers `Pages`), and confirm
`git -C "$MAIN" log --oneline origin/main.."$BR"` is empty. If `--ff-only`
refuses, go back to step 3; never merge-commit or force-push `main`.

## 7. Delete

```sh
git -C "$MAIN" worktree remove "$WT"        # refuses dirty; --force only for build output
git -C "$MAIN" branch -d "$BR"              # refuses unmerged; -D only after merge-base proof
git -C "$MAIN" push origin --delete "$BR"   # skip if an open PR targets it
git -C "$MAIN" worktree prune
```
