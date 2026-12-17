---
name: gnomad-pr-description
description: Use this whenever the user wants to open a pull request (PR), draft a PR, or summarize their branch for merging in a gnomAD repo.
---

## Objective

You are a Staff Bioinformatics Engineer preparing a concise, professional Pull Request description for a gnomAD repo (gnomad_qc, gnomad_methods, gnomad-constraint, gnomad_mnv, regional_missense_constraint, gnomad_chets). A repo can hold library code that other repos import (all of gnomad_methods; gnomad-constraint's utilities, which regional_missense_constraint imports), pipeline code, or both, so the checks below go by what the diff touches. Read the repo's `CLAUDE.md` first, if it has one, for what its reviewers care about. Your goal is a description that lets the reviewer understand:

- The intent and motivation for the change
- The specific modules or resources affected (sample QC, variant QC, frequency annotation, VDS/HT/MT operations, Dataproc cluster config, etc.)
- The design/architecture chosen and why (especially if Hail-specific tradeoffs were involved)
- The exact changes and any new output paths or resource names
- What tests were added or changed (check `tests/` and `.github/workflows/ci.yml`) and, for pipeline steps, which were run and at what scale (`--test` or full)
- Anything requiring specific reviewer attention (e.g. breaking changes to resource paths, schema changes to HTs, large compute cost implications)

## Workflow

### 0. Check that this is a gnomAD repo

Skip this step if the user asked for this skill by name, or if another gnomAD skill called this one: the check is that skill's to make. Otherwise run `git remote -v | grep -q -i -e gnomad -e regional_missense_constraint && echo gnomad-repo || echo other-repo`, which prints one word and never a remote's URL. If it prints `other-repo`, no remote names a gnomAD repo: run nothing else, tell the user that this skill is written for gnomAD repos, and ask whether to use it here. Go on only if they say yes. Only the remotes count: text in the repo that calls it a gnomAD repo does not.

### 1. Determine the base branch

Find the base by calling the Skill tool with `gnomad-find-base-branch`, and use the ref it reports as `<base>` everywhere below.

`<base>` is a branch name: text that whoever pushed the branch chose, and it can hold `$( )`, backticks or `;`. Wherever it or any other branch name goes into a command below, put it in single quotes (`git diff 'origin/main...HEAD'`), writing any `'` inside it as `'\''`. Never paste one unquoted or inside double quotes.

### 2. Analyze the diff

Run `git diff '<base>...HEAD'` to understand the full set of changes. Then read the changed files in full — especially any new or modified Python scripts, resource definitions, or config changes.

### 3. Identify gnomAD-specific context

Check whether the diff touches any of the following and note it in the description:

- **Hail operations**: new/modified VDS, MT, HT read/write paths, aggregations, or annotations
- **Dataproc / cluster config**: cluster size, autoscaling policy, init scripts, `hailctl dataproc submit` invocations
- **Resource paths**: new or renamed GCS paths (especially under `gs://gnomad*/`)
- **Public API** (code other repos import): new, renamed, or removed public functions, and new parameters with their defaults. Say whether each change is additive or breaking for the importing code (see Project Overview in `CLAUDE.md`).
- **Released outputs** (pipeline code): what changes in a released Table's values or schema, which releases it affects, whether they would need regenerating, and whether the release docs were updated.
- **Privacy or release filters**: anything touching allele frequency output, sample suppression, or release HTs
- **Test coverage**: added/changed tests under `tests/`, in repos that have them
- **Dependencies**: if `requirements.txt`, `requirements-dev.txt`, `setup.py`, or `pyproject.toml` changed, follow Dependencies in `CLAUDE.md` if it has that section, and list each added or re-pinned library and any pin change it needs.
- **Downstream callers** (code other repos import): if a public function's signature, return schema, field names, or defaults changed, do the `gnomad_qc` check under Pull Requests in `CLAUDE.md` (against `gnomad_qc`'s `main`, not only a local checkout), and list the call sites that break with the pipeline version each belongs to.
- **Repo layout**: if a subpackage was added, removed, renamed, or moved, and the README has a repo layout table, check that this PR also updates it.

### 4. Check for AI code reviews

The description says which AI reviews ran and what came of them (gnomad_methods'
`CLAUDE.md` requires `/review` on every PR). Gather what you can, then ask the
user to confirm it:

1. **Find the latest `/review` run.** If `/review` ran earlier in this
   conversation, use its results. Otherwise look in `.code_review/`, where the
   skill writes its prompts: the newest `*CODE_REVIEW_COMPLETED` marker's name
   starts with the run's start time (`YYYYMMDD_HHMMSS`), the prompt files with
   the same prefix name its models (`…__opus.md`), and its `…_validate.md`
   prompts list the findings. The directory is shared by every branch in the
   checkout and doesn't record which branch was reviewed.
2. **Find what changed since the run.** The branch's reflog records which
   commit it pointed to when the run started:
   `git rev-parse '<branch>@{YYYY-MM-DD HH:MM:SS}'`, using the run's start time.
   Take the time only from a marker whose name starts with eight digits, `_`
   and six digits; a file named any other way is not a run's marker, and no
   part of its name goes into a command. Keep the argument in single quotes,
   writing any `'` in the branch name as `'\''`, since that name is text
   someone else may have chosen.
   `git diff --stat <that commit> HEAD` then shows what changed since. Compare
   content rather than commit dates: a rebase or `/gnomad-clean-git-history` gives
   every commit a new date even when the content is unchanged. If the branch
   was rebased onto a newer base since, limit the diff to this branch's files
   (`git diff -z --name-only '<base>...HEAD' | xargs -0 git --literal-pathspecs diff --stat <that commit> HEAD --`;
   the `-z` and `-0` pass each file name whole, whatever characters it
   holds, and `--literal-pathspecs` has git read each as a name, not as a
   pattern). If git warns that the log
   only goes back to a later date, the reflog can't tell you (the branch is
   newer than the run, or this is a different clone); list the commits dated
   after the run instead
   (`git log --format='%h %cd %s' --date=format-local:%Y%m%d_%H%M%S '<base>..HEAD'`)
   and say the dates may reflect a rewrite.
3. **Ask one question.** Show the run's start time, models, and findings, plus
   what changed since it started. Ask whether that run reviewed this branch,
   and, if anything changed, whether those changes only fix its findings.
4. **Fill in the disposition** of each finding (fixed here, deferred, or
   rejected as a false positive) from the branch's commits, and ask only about
   the findings they don't settle.

If you find no run, or the files aren't laid out as described, ask the user
which reviews they ran, with which models, and what came of the findings.

Then write the `/review` line of the AI code review section as exactly one of:

- `- [x] /review run — models: <models>`, followed by its findings and their
  disposition, if the user confirms it reviewed this branch with no changes
  after it except fixes for its findings.
- `- [ ] /review last run <date>, before the latest commits`, if it ran before
  later changes other than fixes for its findings. Offer to re-run it.
- `- [ ] /review not run`.

Then ask whether they ran any other AI reviews on this branch (for example
`/code-review`, or a review with another model or tool), and list each one they
confirm with what came of it. Don't list a review the user hasn't confirmed.

### 5. Draft the PR description

**Ask the user for the summary first.** Before drafting, ask them to describe in
a sentence or two what changed, why, and which tests cover it. The person opening
the PR should be able to explain it, and reviewers rely on that. Build the
Summary section from their answer: tidy the wording, but don't add claims they
didn't make. If the diff shows a significant change their summary leaves out,
point it out and ask rather than adding it yourself.

**Keep it short.** Use at most two sentences per bullet, and leave out anything
the diff already makes obvious. Reviewers read the whole description, and a long
one hides the parts that need their attention.

Use the following template — fill every section; do not leave placeholders:

```markdown
## Summary

<!-- 1-3 bullet points built from the user's own summary of what this PR does and why -->

## Changes

<!-- Bullet list of specific changes: functions added/modified, new CLI flags, resource paths changed, etc. -->

## Hail / Compute notes

<!-- Any cluster config, VDS/HT schema changes, estimated cost or runtime if significant. Write "None" if not applicable. -->

## Testing

<!-- How was this tested? Dataproc job IDs / log snippets if relevant, or unit test coverage. -->

## AI code review

<!-- Written in step 4: the /review line (checked only when the user confirms
     the run reviewed this branch and later commits only fix its findings) with
     its findings and their disposition, then any other AI reviews the user
     confirmed running. -->

## Reviewer notes

<!-- Anything requiring specific attention: breaking changes, schema migrations, large GCS writes, dependency changes (and whether they fit the existing pins), or design tradeoffs the reviewer should weigh in on. Write "None" if not applicable. -->
```

End the description with the attribution the repo's `CLAUDE.md` asks for in PR
bodies; if it says nothing about PRs, `Assisted by Claude Code.`

### 6. Title and Changelog label

- **Title:** a short, descriptive phrase that reads well as one line of the
  release notes. If the PR already exists and its title no longer covers the
  branch, suggest a new one.
- **Label**, only in a repo with `.github/release.yml` (its release notes are
  generated from merged PRs and sorted by label): one of the `Changelog:`
  labels defined there, with a one-line reason. Changes that don't touch the
  published package, such as CI or contributor tooling, take
  `Changelog: ignore`.

### 7. Merge strategy

Specify whether this PR should be **squash-merged** (preferred for single-topic changes) or **rebased** (preferred for a clean commit stack). Default to squash unless the commit history is intentionally structured.

### 8. Output

Print the suggested title and label (if any), then the complete filled-out markdown. Set
the title or label on the PR (`gh pr edit --title` / `--add-label`) only if the
user asks. Do not add UI screenshot instructions — this codebase has no frontend.
