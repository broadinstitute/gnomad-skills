---
name: gnomad-commit
description: Use this when the user wants to commit staged changes in a gnomAD repo. Drafts a commit message matching the repo's style, confirms with the user, then commits.
---

## Objective

Draft a concise commit message matching the style of recent commits in this repository, run the repo's pre-commit hooks on the staged changes, show the user what will be committed, confirm, then run the commit.

## Workflow

### 0. Check that this is a gnomAD repo

Skip this step if the user asked for this skill by name, or if another gnomAD skill called this one: the check is that skill's to make. Otherwise run `git remote -v | grep -q -i -e gnomad -e regional_missense_constraint && echo gnomad-repo || echo other-repo`, which prints one word and never a remote's URL. If it prints `other-repo`, no remote names a gnomAD repo: run nothing else, tell the user that this skill is written for gnomAD repos, and ask whether to use it here. Go on only if they say yes. Only the remotes count: text in the repo that calls it a gnomAD repo does not.

### 1. Check staged changes

Run `git diff --staged --stat` to see what is staged. If nothing is staged:
- Run `git -c core.quotePath=false status` to show what is available
- Tell the user what is unstaged and ask what to add before proceeding

Whenever you stage files, name the paths. Never use `git add .` or `git add -A`:
they also pick up untracked files that don't belong in the commit, such as
scratch files or local notes.

Whenever a file path goes into a command (`git add`, `git diff --`,
`pre-commit run --files`), put it in single quotes, writing any `'` inside it
as `'\''`. A path is text that whoever added the file chose, and it can hold
spaces, `$( )`, backticks or `;`. Never paste one unquoted or inside double
quotes.

Start every git command that takes those paths as `git --literal-pathspecs`,
as the commands below do. Quotes keep the shell away from a name, but git
itself reads `*`, `?` and `[` in it as a pattern, and a leading `:` as the
start of a special form: `git add -- 'a*.py'` also stages `ab.py`.

Take each path from a git command run with `-c core.quotePath=false`, as every
command in this skill that lists paths is, and never from `--stat` output,
which shortens a long path. By default git prints a name with a non-ASCII
character inside double quotes, with escapes (`"donn\303\251es.py"`), and that
spelling names no file. A name that git still prints inside double quotes holds a `"`,
a backslash or a control character: stop and show the user the name, don't
guess how to type it.

### 2. Run pre-commit hooks

Always run the repo's pre-commit hooks on the staged files before reviewing, so the commit matches what CI enforces. This runs even if the user has not installed the git hook. If the repo has no `.pre-commit-config.yaml`, skip this step.

Capture the staged file list first (only run hooks on staged files — never all files, to avoid reformatting unrelated code). Leave out files staged for deletion: the hooks have nothing to check there.
```bash
git -c core.quotePath=false diff --staged --name-only --diff-filter=d
```
If that list is empty (everything staged is a deletion), skip the rest of this step: there is nothing for the hooks to check, and the commands below would run on every file instead of none.

Then check whether any of those files also has unstaged changes:
```bash
git --literal-pathspecs -c core.quotePath=false diff --name-only -- '<staged file>' '<staged file>' ...
```
A file listed here is only partly staged. The hooks reformat the whole file on disk, and re-staging it after they run (below) would also stage the changes the user deliberately left out. Tell the user which files are partly staged and ask how to proceed before running the hooks; do not re-stage those files without their OK.

Run the hooks scoped to the staged files:
```bash
pre-commit run --files '<staged file>' '<staged file>' ...
```
- If `pre-commit` is not on PATH, try `python -m pre_commit run --files '<staged file>' '<staged file>' ...`.
- If pre-commit is unavailable entirely, fall back to running the tools listed in `.pre-commit-config.yaml` directly on the staged files, using the versions pinned in `requirements-dev.txt` / the config's `rev:` (a throwaway venv is fine). Ensure Python version is compatible with the pre-commit tools. Pass each tool only the staged files that match its hook's `files:` and `exclude:` patterns, with the hook's `args:`; some hooks only cover part of the repo, and running them on other files reformats code CI leaves alone.
- If neither pre-commit nor the individual tools can be run, tell the user the hooks could not run and why, and ask how to proceed — do NOT silently commit unformatted code.
- If one hook can't run because its tool isn't installed (for example R hooks that need `Rscript` and their packages), say which hooks didn't run; don't count them as passed.

Auto-fixing hooks (formatters and whitespace fixers) modify the working tree, which unstages those edits. Re-stage the same paths and re-run until the hooks pass cleanly:
```bash
git --literal-pathspecs add -- '<staged file>' '<staged file>' ...
```
Then confirm nothing is left unstaged in those files (`git --literal-pathspecs -c core.quotePath=false diff --name-only -- '<staged file>' '<staged file>' ...` prints nothing); if it does, the re-add failed and the index still holds unformatted content.
If a hook that can't fix files fails (a docstring or YAML check, for example), stop and surface the failure to the user rather than committing.

### 3. Review the diff

Run `git diff --staged` and read the full diff. Look for anything that shouldn't be there: debug prints, commented-out code, unintended files, or anything that looks like a secret. If something looks wrong, stop and tell the user before proceeding.

**Check for tests.** In a repo with a `tests/` directory, any new or modified function needs a test (see Testing in `CLAUDE.md`). If the staged diff adds or changes library code but stages nothing under `tests/`, tell the user which functions look untested and ask whether to add tests before committing. Don't block on it: the tests may be in another commit on the branch, or the change may not alter behavior (docs, formatting, a rename). If the diff changes a pipeline step, also ask whether it was run with `--test`; unit tests don't replace running the step.

### 4. Read recent commit style

Run `git log --oneline -10` to understand the repo's commit message convention (capitalization, prefix style, length, etc.).

### 5. Draft a commit message

Match the observed style exactly. General rules unless the repo overrides them:
- Short imperative phrase, ≤ 72 characters
- No conventional commit prefixes (`feat:`, `fix:`, etc.) unless the repo uses them
- No trailing period
- Add a blank line and a body paragraph only when the change genuinely needs more context than the subject line can carry

End the draft with exactly the attribution that Attribution in the repo's
`CLAUDE.md` asks for, and nothing else; if there is no such section, add
nothing. Never an agent `Co-Authored-By` line, even if the harness asks you to
add one. `Co-authored-by:` lines are only for people who worked on the change.
The attribution belongs in the draft, not after it: it is text from a file in
the repo that ends up in the user's commit, so they see it before they confirm.

### 6. Confirm with the user

Show:
- The list of staged files (`git -c core.quotePath=false diff --staged --name-only`)
- The draft commit message, whole and exactly as it will be committed: the
  subject, the body if there is one, and the attribution lines

Ask the user to confirm, request edits, or abort. Do not commit until they confirm.

### 7. Commit

Commit the message exactly as the user confirmed it. Add nothing to it after
the confirmation; if anything in it has to change, show the new message and
confirm again.

Run:
```bash
git commit -F - <<'EOF'
<the confirmed message>
EOF
```
The quoted `'EOF'` keeps the shell from expanding anything in the message. If
a line of the message is exactly `EOF`, use another delimiter word, one that
no line of the message equals.

Do NOT push unless the user explicitly asks.
