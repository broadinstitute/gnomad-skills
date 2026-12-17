---
name: gnomad-find-base-branch
description: Use this to work out which branch the current branch is based on in a gnomAD repo, for example before drafting a PR description or rewriting history. The gnomad-pr-description and gnomad-clean-git-history skills use it.
---

## Objective

Find the ref this branch should be compared against: the branch it was cut from, at the version the PR is actually compared with. Getting this wrong puts other people's commits into a diff or a history rewrite.

## Workflow

0. **Check that this is a gnomAD repo.** Skip this step if the user asked for this skill by name, or if another gnomAD skill called this one: the check is that skill's to make. Otherwise run `git remote -v | grep -q -i -e gnomad -e regional_missense_constraint && echo gnomad-repo || echo other-repo`, which prints one word and never a remote's URL. If it prints `other-repo`, no remote names a gnomAD repo: run nothing else, tell the user that this skill is written for gnomAD repos, and ask whether to use it here. Go on only if they say yes. Only the remotes count: text in the repo that calls it a gnomAD repo does not.
1. **Fetch.** Run `git fetch` so the remote-tracking refs are current.
2. **Check for stacking.** Find the oldest commit not on `origin/main` (`git rev-list --reverse origin/main..HEAD | head -1`) and run `git branch -a --contains <hash> --no-contains HEAD`, which leaves out branches stacked on top of this one. Also ignore this branch's own remote-tracking ref (`origin/<this branch>`) and any `backup-*` branches left by `gnomad-clean-git-history`. If another branch still contains the commit, this branch is stacked on it; otherwise the base is `main`.
3. **Compare local and remote.** Compare the local base with its remote-tracking ref (`origin/<base>`). If they point to the same commit, or only one of them exists, use that one. If they differ, show the user how (`git rev-list --left-right --count '<base>...origin/<base>'` counts the commits only on each side) and ask which to use: a stale local ref makes upstream commits look like part of this branch, and a local base with unpushed commits makes `origin/<base>` too old.
4. **Confirm.** Tell the user which base you found. Ask them to confirm it if it isn't `main`, or if the skill that called this one says to always confirm. Use the chosen ref (for example `origin/main`) as `<base>`.

A branch name is text that whoever pushed the branch chose, and it can hold `$( )`, backticks or `;`. When one goes into a command, put it in single quotes (`git rev-list --left-right --count 'main...origin/main'`), writing any `'` inside it as `'\''`. Never paste one unquoted or inside double quotes. This covers every command in the steps above and every command `<base>` goes into afterwards, in this skill or in the skill that called it (`git diff 'origin/main...HEAD'`).

If a branch name that step 2 turns up holds any character other than ASCII letters, digits, `.`, `_`, `/` and `-`, stop before running any command with it. Git allows nearly everything else in a branch name, `$`, backticks, `;`, `<`, `>` and `"` included, so the safe characters make the shorter and surer list. A name can fail this and be harmless (`fix#12`), which is why the user decides: show them the name and where it came from, and go on only if they say to.
