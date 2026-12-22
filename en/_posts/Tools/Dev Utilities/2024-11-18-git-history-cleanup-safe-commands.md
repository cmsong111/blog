---
title: "Cleaning up Git commit history before a review"
description: "Rework local commits with reset, amend, and interactive rebase. Protect a remote branch with force-with-lease and recover commits with reflog."
date: 2024-11-18 12:00:00 +0900
tags: [git, automation, dx]
alt_url: /posts/git-history-cleanup-safe-commands/
mermaid: true
---

> Several checkpoints make sense while I'm building a feature. Before review, I group them into commits with a clear purpose, then use Git's lease and recovery tools if I need to update a published feature branch.

> The commands use Git 2.30 or later. `--force-if-includes` became available in Git 2.30.
{: .prompt-info }

## Start with the three states Git tracks

While building a feature, it's natural to accumulate checkpoint commits like `wip`, `fix typo`, or `try again`. Opening a pull request with those untouched scatters the intent across noisy diffs, raises review overhead, and breaks tools like `git bisect` or selective `git revert` whenever intermediate commits fail to compile.

Knowing **when not to rewrite history** saves effort as well. If your team squash-merges every small PR into a single commit on `main`, spending ten minutes sculpting local commits adds little value. On medium-to-large pull requests that mix refactoring with new behavior, however, grouping changes into clean, buildable logical commits pays off immediately during review and future incident triage.

Every cleanup starts with understanding how `git reset` interacts with Git's three state trees: **`HEAD`** (the current branch tip), the **Index / Staging Area**, and the **Working Directory**.

| Mode | HEAD | Staging Area (Index) | Working Directory | Typical use |
| :--- | :---: | :---: | :---: | :--- |
| `--soft` | Moves | Preserved | Preserved | Combine commits or rewrite commit messages |
| `--mixed` (default) | Moves | Reset | Preserved | Re-stage files and hunks into clean logical commits |
| `--hard` | Moves | Reset | Reset (discards edits) | Throw away local tracked changes and return to a snapshot |

`--soft` and `--mixed` never touch files in your working directory, so they are safe for everyday reorganization. `--hard`, on the other hand, immediately overwrites tracked working-tree modifications—always check `git status` and commit or stash anything you care about before running it.

## Amend one commit or rebuild a group

### Polish the latest commit (`git commit --amend`)

When you forget a file or spot a typo in the commit you just created, `--amend` replaces the branch tip in one step.

```bash
# Stage a missing file and amend without changing the message
git add src/main/kotlin/com/example/auth/TokenValidator.kt
git commit --amend --no-edit

# Replace the latest commit message
git commit --amend -m "feat: validate JWT expiration"
```

Under the hood, `--amend` doesn't mutate the existing commit object in place; it writes a brand-new commit with a new SHA-1 hash and moves the branch pointer to it. If the previous commit was already pushed to the remote, a plain `git push` will be rejected as a non-fast-forward update.

### Unpack and regroup multiple WIP commits (`git reset --soft`)

When five or six messy WIP commits have piled up on a feature branch, my go-to pattern is resetting softly back to the base branch (`main`) and re-committing cleanly by feature boundary. Make sure local `main` still points to the commit you branched from (or use the exact merge-base commit) so you don't accidentally revert unrelated commits.

```bash
# 1. Move back to main and keep all changes staged
git reset --soft main

# 2. Unstage and commit each logical change
git reset
git add src/main/kotlin/com/example/auth/
git commit -m "feat: issue and validate auth tokens"

# 3. Select hunks when one file contains several changes
git add -p src/main/kotlin/com/example/user/UserService.kt
git commit -m "refactor: simplify user lookup dependencies"
```

Running `git reset` without arguments clears the staging area while keeping every edit intact in the working tree. From there, stage whole directories for cohesive features and use `git add -p` to split mixed edits inside a single file by hunk. Inspect `git diff --cached` before each commit to make sure every commit stands on its own.

### Edit specific middle commits (`git rebase -i`)

When most of your branch is already clean and only a few middle commits need squashing or rewording, interactive rebase is faster than rebuilding the entire branch.

```bash
git rebase -i HEAD~4
```

In the editor, change the action word in front of each commit to `pick` (keep), `reword` (edit message), `squash` (merge into previous and edit message), `fixup` (merge into previous and discard message), or `drop` (remove). Git replays the sequence from oldest to newest. If early patches are tightly tangled and replay triggers repeated merge conflicts, abort with `git rebase --abort` and fall back to the `reset --soft` workflow—it's almost always cleaner.

## Publish rewritten work with a lease

Once you rewrite local commits, your feature branch diverges from the remote copy, requiring a force push. Plain `git push --force` blindly overwrites the remote branch regardless of what happened on the server, which can silently erase commits pushed by a teammate or a CI bot.

`--force-with-lease` prevents that mistake using a **Compare-And-Swap (CAS)** check. Git sends the expected remote commit hash stored in your local remote-tracking ref (`refs/remotes/origin/<branch>`). The server accepts the update only if the actual remote `HEAD` still matches that expected hash.

```mermaid
flowchart TD
    A["Push with a lease"] --> B["Compare expected and actual tips"]
    B -->|"Match"| C["Update remote branch"]
    B -->|"Mismatch"| D["Reject stale lease"]
    D --> E["Fetch and integrate changes"]
```

If a colleague pushed a new commit to `feat/auth` in the meantime, Git rejects the push safely instead of overwriting their work.

```bash
$ git push --force-with-lease origin feat/auth
To github.com:example/backend-api.git
 ! [rejected]        feat/auth -> feat/auth (stale info)
error: failed to push some refs to 'github.com:example/backend-api.git'
```

> Watch out for background `git fetch` in IDEs: if your editor automatically fetches in the background, `refs/remotes/origin/<branch>` silently advances to the new remote tip even though you never merged it locally, bypassing the default `--force-with-lease` check. Pairing it with `--force-if-includes` (Git 2.30+) adds a second check verifying that the remote tip actually appears in your local reflog before allowing the overwrite.
{: .prompt-warning }

Save the combined flags as a global Git alias so you never fall back to raw `--force`:

```bash
git config --global alias.pushf "push --force-with-lease --force-if-includes"
```

When a lease check rejects your push with `stale info`, treat it as a signal to run `git fetch origin`, inspect what changed on the remote branch with `git log origin/feat/auth..HEAD` and `git log HEAD..origin/feat/auth`, and integrate the remote commits via rebase or merge before pushing again. That short verification step keeps rewritten feature branches safe even when multiple engineers collaborate on the same pull request.

## Recover an old tip from reflog

Even if a `git reset --hard` or a botched rebase drops commits from `git log`, Git doesn't immediately delete the underlying commit objects. Every movement of `HEAD` is recorded locally in the **reflog**. By default, Git keeps reachable reflog entries for **90 days** (`gc.reflogExpire`) and unreachable entries for **30 days** (`gc.reflogExpireUnreachable`).

```bash
$ git reflog -n 5
3ec7167 (HEAD -> feat/login) HEAD@{0}: commit: feat: add login flow
4e692b9 (main) HEAD@{1}: reset: moving to main
2b09b38 HEAD@{2}: commit (amend): fix typo
2b09b38 HEAD@{3}: commit: fix typo
acf8597 HEAD@{4}: commit: wip
```

Locate the entry right before the mistake (`HEAD@{2}` in this example) and either reset directly or branch off it to compare safely before overwriting your current working tree.

```bash
# Option 1: Reset directly to the prior tip
git reset --hard HEAD@{2}

# Option 2: Inspect the prior tip on a recovery branch
git switch -c recovery/login HEAD@{2}
```

Keep one strict limitation in mind: `reflog` only tracks commits and ref movements that Git actually recorded. Uncommitted edits in your working directory that were never staged or committed cannot be recovered from `reflog`, which is why a quick temporary commit or `git stash` before destructive resets is a habit worth keeping.

## Preserve history that others depend on

Limit history rewrites strictly to **personal feature branches**. Changing commit hashes on shared branches like `main` or `develop` forces every teammate's local branch to diverge, causing duplicate commits and cascading merge conflicts across the team.

When you need to undo a commit that has already landed on a shared branch, leave the history intact and append an inverse commit with `git revert`. For a merge commit, specify `-m 1` to keep the mainline (`main`) parent.

```bash
git revert <commit-to-revert>
# For a merge, select the mainline parent (parent 1 here)
git revert -m 1 <merge-commit>
```

Enable branch protection rules to block force pushes on primary branches, and rely on `reset --soft` / `rebase -i` → `git pushf` (`--force-with-lease --force-if-includes`) → `reflog` recovery on your own feature branches.

### Pre-cleanup checklist

- [ ] Confirmed the branch being rewritten is a personal feature branch and not a shared branch like `main` or `develop`.
- [ ] Checked `git status` and backed up any uncommitted work with a temporary commit or `git stash` before running `reset --hard` or `rebase -i`.
- [ ] Configured and used `--force-with-lease --force-if-includes` (`git pushf`) instead of raw `--force` when updating a remote feature branch.
- [ ] Used `git revert` (with `-m 1` for merge commits) rather than history rewriting whenever undoing commits already merged into shared branches.

{% linkpreview "https://git-scm.com/docs/git-push" %}

{% linkpreview "https://git-scm.com/docs/git-reflog" %}
