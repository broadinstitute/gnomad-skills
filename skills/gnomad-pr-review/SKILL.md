---
name: gnomad-pr-review
description: Thorough multi-agent review of a large gnomAD Hail pipeline PR (gnomad_qc, gnomad_methods, gnomad-constraint, gnomad_mnv, regional_missense_constraint, gnomad_chets) - one reviewer agent per file, local repros, end-to-end checks of High findings, and a ranked REVIEW.md with draft PR comments. Read-only - never posts, never submits to Dataproc or Batch.
argument-hint: "[PR number, URL, or branch] [model=opus|sonnet|fable, or core:M,pipeline:M,tests:M,docs:M] [second-opinion=no|fable|sonnet] [second-opinion-scope=all|medium|high] [findings=all|one], or: cleanup [PR number]"
disable-model-invocation: true
---

# gnomAD PR review

Review a pull request the way a careful senior reviewer would, using one agent per file or area, and hand the user a ranked list of findings they can edit and paste into GitHub.

The target is the PR the user named in the invocation (number, URL, or branch). If they didn't name one, use the PR for the current branch (`gh pr view`). The PR can be in a sibling repo (e.g. `../gnomad-constraint`); work in that repo's directory.

The invocation can also carry options as `key=value` words after the PR:
- `model=...`: which model the reviewer agents use for each part (see "Model choice"). One model (`model=fable`) applies to every part; `part:model` pairs (`model=core:fable,tests:opus`) override those parts and leave the rest at their defaults.
- `second-opinion=no|fable|sonnet`: off, or the model that checks Opus agents' findings; Sonnet and Fable findings are checked by Opus (Phase 6).
- `second-opinion-scope=all|medium|high`: which findings get a second opinion: every High, Medium and Low finding, High and Medium (default), or High only.
- `findings=all|one`: how the findings reach the user at the end: the full chat summary at once (default), or one finding per turn, next on request (Phase 7).

Any option given here answers the matching Phase 1 question, so don't ask it again. If a value isn't recognized, ask.

If the first word is `cleanup`, don't review anything: go straight to Phase 8. With a PR number, clean up that review's directory; if more than one review directory matches that number (another repo, or a repeat review's `..._review_2`), ask which. With none, list every `/tmp/*_pr*_review*` directory and every stale worktree entry and ask which to clean up. The trailing `*` picks up the suffixed directories that Phase 0 step 2 offers.

## How the user wants this done

- **Plan first.** Size up the PR, then tell the user your plan and wait for a go-ahead before starting the review. If the plan changes along the way, tell them.
- **Read-only.** Never post comments or reviews, never commit or push, never submit to Dataproc or Hail Batch, never run `hailctl`, and never write to GCS. Reading GCS (even small reads) also needs the user's OK first. All of Us or other individual-level data must never be read locally, ever.
- **Work in the review directory, never in the user's checkout.** The session usually starts in the user's own checkout. The review runs in a separate worktree under `{REVIEW_DIR}`. Once it exists (Phase 2), every command runs from there (`cd {REPO_PATH} && ...` or `git -C {REPO_PATH} ...`), including one-off checks. Before that, Phase 0 reads the PR only through git (`git diff --stat`, `git show origin/<head>:<path>`), which doesn't depend on what the user has checked out, plus `git status`. A tool run from the user's checkout can write into it without being asked: an `.Rprofile`, a cache, a formatter. The only commands that change anything in the user's repo are `git fetch` and `git worktree add` and `remove`.
- **One agent per file, and the agents talk.** When one file uses another file's functions, the owning agents check the hand-off with each other.
- **Ranked output with locations.** Every finding gets a priority, a file:line (at the review commit), the function name, and a draft PR comment.
- **Raise what matters.** A finding being real isn't enough to raise it. Before anything is presented, check what the author already says about it, whether anything is wrong on a normal run, and whether a failure would be loud or silent (Phase 5). A short list the user can post beats a long one they have to argue down.
- **Write plainly and briefly** in chat, in the file, and in draft comments. Drafts are for the user to edit; write them as a human reviewer would. The user hasn't read the code or the reviewers' reports, so say what the code does and what you're asking for, in words.
- **Use plain language in every draft comment.** Everyday words and full sentences, the way you'd say it to a colleague. No shorthand, no made-up labels, and no unusual word where a common one says the same thing, even if the code or the docs use it. Say what a number is and where it comes from.
- **Check the High findings end to end** before calling the review done (Phase 6). The user expects this every time.
- When the user asks to see the review file, **print its contents in your reply.** Tool output isn't shown to them.

## Model choice

The user picks `opus`, `sonnet` or `fable` for each part:

| Part | What it covers | Default |
|---|---|---|
| `core` | Code that computes the numbers | **Opus** |
| `pipeline` | The main CLI script and step-to-step wiring | **Opus** |
| `tests` | Test files | **Sonnet** |
| `docs` | Docs, config, and resources/constants | **Sonnet** |

- **Opus** goes where the hard cross-function tracing is. **Sonnet** is cheaper and faster, and fine for text-vs-code checks. **Fable** hasn't been compared with Opus as a reviewer yet, so it's never a reviewer default; it is the default second opinion on Opus findings (Phase 6).
- **You (the coordinator) stay on the session's model.** Checking findings and writing up are the hardest part, so say in the plan that an Opus session works best.
- **Don't use Haiku for reviewers;** it's too shallow for this work.
- **If an area mixes parts,** give it the stronger model of the two (Opus or Fable over Sonnet).

## Phase 0: Size up the PR (before the plan)

1. Get the PR facts. Run:
   ```bash
   gh pr view <PR> --json number,title,author,headRefName,baseRefName,additions,deletions,changedFiles,url
   gh pr view <PR> --json body -q .body
   ```
2. Set `REVIEW_DIR=/tmp/<repo>_pr<N>_review`, for example `/tmp/gnomad-constraint_pr66_review`. If it already exists, an earlier review of this PR left it: don't write into it. Ask the user whether to clean it up first (Phase 8) or to use a new directory with a suffix, such as `..._review_2`. Otherwise create it.
   Collect what others have already said, so agents don't repeat it. Save it to `{REVIEW_DIR}/existing_comments.md`:
   ```bash
   gh api repos/<owner>/<repo>/pulls/<PR>/comments --paginate -q '.[] | "=== \(.path):\(.line // .original_line) [\(.user.login)]\n\(.body)\n"'
   gh pr view <PR> --json comments -q '.comments[] | "[\(.author.login)] \(.body)"'
   gh pr view <PR> --json reviews -q '.reviews[] | select(.body != "") | "[\(.author.login) \(.state)] \(.body)"'
   ```
   The three commands get inline comments, conversation comments, and the summary text of submitted reviews.
   Read the author's own comments closely; they often document known problems.
   Their line numbers can refer to an older commit; re-check against the PR head before treating anything as already raised.
3. Size it up:
   - `git fetch`, then run `git diff --stat origin/<base>...origin/<head>`.
   - Get the line count of each changed file at the PR head: `git show origin/<head>:<path> | wc -l`. Don't count the files in the user's checkout, which may be on another branch.
   - For big files, list the functions with `git show origin/<head>:<path> | grep -n "^def "`.
4. Check whether the local branch matches the PR head. If it's ahead (unpushed commits), offer to review the local commits in Q1, and size them with `git diff --stat origin/<base>...HEAD`. Call the commit you review the *review commit*; every line number refers to it.
   Save the output of `git status --short` in the user's checkout to `{REVIEW_DIR}/checkout_status.txt`. It is compared at the end, to show the review changed nothing there.
5. Check the local environment: the Python and Hail version, and the gnomad_methods version and commit. Compare them with what the PR needs (CI config, requirements, any functions it imports from gnomad_methods).
   Pick the one gnomad_methods commit the PR will run with (usually `main`; a branch, if the PR depends on an unmerged gnomad_methods PR). Reviewers read only that copy; if the local checkout is on a different commit, note that a worktree at that commit is needed (made in Phase 2).
   Do the same for every other gnomAD repo the PR imports from, gnomad_qc for example. The brief has one line for these: repeat it for each repo, or delete it if there are none.
6. If the PR description says this skill already ran, do the full review anyway. Don't shrink the plan or skip an area, and never tell a reviewer to leave something out because an earlier run covered it. What the earlier run found is used later, when you rank the findings (Phase 5), not to decide what gets looked at. It can also help you run this review better, for example by pointing reviewers at the areas where the earlier run found problems.

## Phase 1: Present the plan and ask

Tell the user:
- The PR, its size, and where the code is (source vs. tests vs. docs).
- The agent split: one per file. Split any file over about 1,000 lines into stages at function boundaries. Group small related files together. Give the tests one or two agents, and docs plus config one agent.
- How the agents will talk to each other (call map, roster, peer messages, then a second round run by you).
- How findings get checked (Phases 5 and 6), and the output format.
- The ground rules: read-only, no Dataproc or Batch.
- The cost: many agents, heavy on tokens, and it takes a while.

Then ask, giving your recommended answer for each. Skip any question the invocation options already answered.
1. **Which commit.** Only ask this if the local branch is ahead of the PR head: review the PR head, or the local commits? Reviewing local commits means line numbers match GitHub only after they're pushed, and uncommitted changes are never included. Either way the review runs in a separate worktree, not in the user's checkout.
2. **Tests.** Static review only (no Hail is run at all: High findings are confirmed by reading the code, tagged `[code]`, and the write-up says no repro was run), or set up a separate venv and run the tests and local repros (local Spark, hand-built Tables only)?
3. **Scope.** Everything, including tests, docs and config, or source code only?
4. **Reviewer models.** The defaults (recommended), all Opus, all Fable, or set each part? In the plan, show which areas get which model under the defaults.
5. **Second opinion on the findings.** No, or yes with Fable (recommended) or Sonnet checking the Opus findings? Each costs one extra agent per finding.
   If yes, also ask which findings to cover: High and Medium (default), High only, or every finding, Low included. Covering every finding costs the most, since most findings are Low.
6. **Findings.** All at once in the chat summary, or one at a time, each shown when they ask for the next? Reading a long list of findings is tiring; one at a time keeps each one in focus. `REVIEW.md` is written in full either way.

AskUserQuestion takes at most 4 questions per call. If more than 4 are still open, put the second-opinion and findings questions in a short follow-up call. If the user chooses to set each part, ask one question per part (`core`, `pipeline`, `tests`, `docs`; options Opus, Sonnet, Fable) in their own follow-up call.

Wait for answers.

## Phase 2: Setup

1. **Check out the review commit in a separate worktree** at `{REVIEW_DIR}/repo` (`git worktree add --detach`), never in the user's own checkout. Record its short SHA. `{REPO_PATH}` in the brief is that worktree, and the call map, tests and repros all run from there. If the gnomad_methods commit the PR runs with isn't the local checkout's, make a worktree for it under `{REVIEW_DIR}/gnomad_methods` and point `{GNOMAD_METHODS_PATH}` at it. Do the same for every other gnomAD repo the PR imports from, gnomad_qc for example: make a worktree under `{REVIEW_DIR}/<repo>` if its local checkout isn't on the commit the PR runs with, and put that path on the repo's line in the brief. `{OTHER_REPO_PATHS}` is those repos' paths joined with `:`.
2. **Test environment**, if approved:
   - Create the venv in `{REVIEW_DIR}/venv` with `uv venv --python <CI's version>` (or `python -m venv` if uv isn't installed). If the repo has no CI config, use the Python and Hail versions of the user's environment.
   - Install in the same order CI does (or the repo's `requirements*.txt` if there is no CI), then check that `hl.version()` matches CI's Hail.
   - Check whether gnomad_methods excludes the Hail version CI installs (e.g. `hail!=0.2.139` in its `requirements.txt`). That's a finding by itself.
3. **Run the tests**, if the user approved running them (Q2) and the repo has a `tests/` directory. With a static review, skip this step and say in the write-up that no tests were run. Run them in the background, and force the local backend:
   ```bash
   PYTHONPATH={GNOMAD_METHODS_PATH}:{OTHER_REPO_PATHS}:{REPO_PATH} \
   HAIL_QUERY_BACKEND=spark \
   PYSPARK_SUBMIT_ARGS="--conf spark.driver.bindAddress=127.0.0.1 --conf spark.driver.host=127.0.0.1 --driver-memory 4g pyspark-shell" \
   python -m pytest -q -rfEsxX --durations=10 -p no:cacheprovider
   ```
   `PYTHONPATH` replaces any value from the user's shell, so the tests import the copies of gnomad_methods and the other repos that the reviewers read and the repros use, not a checkout the shell happens to list first. Leave `{OTHER_REPO_PATHS}` and its colon out when the PR imports from no other repo.
   Report passed, failed, skipped, xfail and xpass counts. Explain every skip; a wrong environment shows up as skips, not failures. Zero xfail means any bug found is either untested or locked in by a test.
4. **Run CI's lint commands**, copied from `.github/workflows/ci.yml`, or the pre-commit hooks if the repo has those but no CI. Also run pylint once with warnings enabled, to spot dead code.
   **Never let one of these change a file in `{REPO_PATH}`.** Some CI steps and most pre-commit hooks format in place, which breaks the read-only rule, moves line numbers off the review commit, and leaves a worktree that Phase 8 can't remove.
   - Run each formatter in its check or diff mode (`black --check`, `isort --check-only`, `autopep8 --diff`). If you aren't sure a command has one, skip it and say so in the write-up.
   - Run pre-commit hooks only on a scratch copy of the repo (see the end of this phase).
   - Set the environment variables the CI job sets. In a repo whose `.Rprofile` activates renv, any `Rscript` call installs renv into the checkout unless `RENV_CONFIG_AUTOLOADER_ENABLED=false` is set, as gnomad-constraint's CI does.
   - Afterwards, check `git -C {REPO_PATH} status --short` is empty.
5. **Build the call map.** This skill's `callmap.py` does it; run it from `{REPO_PATH}`:
   ```bash
   python ${CLAUDE_SKILL_DIR}/callmap.py <src files...> --split <big_file>:<line>,<line> > {REVIEW_DIR}/callmap.txt
   ```
   It lists every function used across areas, with every caller as `file:line(function)`, including tests. A count such as `x3` follows when one function uses the name more than once.
6. **Write the brief.** Copy `${CLAUDE_SKILL_DIR}/reviewer_brief.md` to `{REVIEW_DIR}/brief.md` and fill in every placeholder.
   With no review venv, point `{PYTHON}` and `{HAIL_SRC}` at the user's existing Hail environment.

Keep everything the review creates under `{REVIEW_DIR}`, so Phase 8 can find it: scratch copies of the repo for breaking code on purpose, extracted files and repro output go in `{REVIEW_DIR}/scratch`. If you fetch a PR into a named ref, note the ref in the ledger.

Make a scratch copy of the repo with `git clone -q {REPO_PATH} {REVIEW_DIR}/scratch/<name>`, or as a plain copy without `.git` when nothing in it needs git. Never use `git worktree add` for one: a scratch copy is changed on purpose, Phase 8 won't remove a worktree that has changes, and a plain directory can simply be deleted.

## Phase 3: Reviewer agents

- **Launch all reviewers in one message**, so they run in parallel. Use `subagent_type: general-purpose`, which has SendMessage.
- **Set `model` on every Agent call to the model chosen for its part** (`opus`, `sonnet` or `fable`; see "Model choice"). Add each agent's model to `roster.md`.
- **Each prompt contains:**
  - the agent's role name, and "read `{REVIEW_DIR}/brief.md` and follow it exactly";
  - its area, with exact line ranges;
  - its callers and callees from the call map, with the owning area of each;
  - a focus list written for that area.
- **Focus lists should name concrete risks**, not generic ones:
  - preprocessing: missing-value handling, freq/meta index alignment, chrX/chrY/PAR, filters;
  - model application: coefficient order, which index each model uses, equivalence between alternative paths;
  - metrics: CI parameterization, z-score sign, which transcripts are ranked;
  - pipeline: every call's signature, step-to-step resource wiring, `--test`/`--overwrite` safety, changed defaults;
  - resources: path collisions, test paths, stale checkpoints;
  - docs: check against the code, not against other docs.
- **Ask each agent to open the external functions it calls** (gnomad_methods at the right commit) rather than assume what they do.
- **The Agent tool has no name parameter.** After launch, write `{REVIEW_DIR}/roster.md` with each area and its agent ID, then send every agent a message pointing to it. When the test results arrive, send them only to agents that are still running, since a message to a finished agent restarts it. For an agent that has finished, check its findings against the results yourself.

## Phase 4: Collect

- As each report arrives, add a condensed entry to `{REVIEW_DIR}/ledger.md`: priority, file:line, one-line claim, confidence, and whether a repro is needed.
- Merge duplicates. A finding reached independently by two agents is stronger; note that.
- **Watch for duplicate or misrouted reports.** A message sent to a finished agent restarts it, and its report may go to the sender instead of you. Agents sometimes tell you about this; check the ledger instead of resending.
- Run a second round only for cross-area questions that are still open, by messaging the owners. Most get settled agent to agent.

## Phase 5: Check every High and Medium yourself

Don't trust agent output by itself; mistakes come back sounding just as confident as real findings.

With a static review (Q2), nothing in this phase runs Hail, Spark or pytest. Skip the repro and break-the-code steps, confirm each finding by reading the code, and tag it `[code]`.

- Re-read the code at every cited line. Confirm line numbers with `grep -n`, and confirm in-diff status from the `git diff -U0` hunks.
- **Check each precondition in the real environment** (`which <tool>`, the installed packages, the files actually in the PR). A finding whose trigger isn't there is ranked by what happens when it is, not by the mechanism; downgrade it if the trigger can't occur on a normal run.
- **Run repros one JVM at a time.** Batch several into one script so Hail starts once. Print `RESULT ...` lines and grep for them.
- **Run repros with `PYTHONPATH={GNOMAD_METHODS_PATH}:{OTHER_REPO_PATHS}:{REPO_PATH}`**, replacing any existing value, so they import the copies the reviewers read. First print `gnomad.__path__`, and the `__path__` of each other repo's package, and check that each starts in its copy.
- For CI claims, read the logs with `gh run view <id> --log-failed` (read-only). Check that the run's branch has the same tests and config as the PR.
- **For "this test can't catch X" claims, break the code on purpose.** Monkeypatch the function with the logic removed (`inspect.getsource` → edit → `exec`), and show that the test still passes.
- Drop or downgrade anything that doesn't hold, or whose trigger can't happen on real data or a normal run. List each dropped finding in a few words under "Considered, not raised". Fix wrong line numbers.

**Then decide whether each finding is worth raising.** The checks above show a finding is real, not that it matters. For every finding, Low included, answer three questions and write the answers in the ledger:

1. **Does the author already know and document it?** Search the PR description, the READMEs and docstrings in the PR, the gnomad_methods copy the PR runs with, and anything the PR links to. Quote what you find.
   - **If the PR description records an earlier AI review,** check each finding against it here. Reviewers report what they find whatever that review said; this is where it counts.
   - **It says the finding was fixed:** check the fix. If it holds, don't raise the finding; list it under "Considered, not raised" as already addressed. If it doesn't hold, raise it and say what's still missing.
   - **It says the author declined or deferred it:** judge the finding on its merits. If you keep it, say in the finding that the author declined it and their reason, and downgrade it if the reason holds.
2. **Is anything wrong today, on a normal run?** Not after some later edit. Check the input that causes the harm, not only the code path: a repro's inputs must be values the real data contains, and a data count must count the harmful case, not every row the code path touches. If a reviewer or second opinion says the trigger may not occur in real data, settle that before ranking.
3. **If it went wrong, would it be loud or silent?** A crash or a failed check on the first `--test` run is loud. A wrong number or a stale output with no error is silent.

- **Already documented as how the code is meant to behave:** drop it, or keep a Low that asks only for what's missing, such as a pointer in a docstring. A finding that an earlier review recorded as fixed or declined isn't covered by this; it follows the two bullets under question 1.
- **Correct today and loud on failure:** Low at most, and usually left out.
- **Medium** needs something wrong today, or a silent wrong result on a run a user would really do.
- **A missing test is ranked by what it would cover:** Medium for critical logic, Low for an edge case; the brief defines both. Check the reviewer's call yourself: it is critical only if every normal run goes through that logic and a regression there would silently change a result.
- **Read a doc sentence in its most reasonable sense** before calling it wrong. If a fair reader wouldn't be misled, it's a clarity suggestion at most.
- **When the evidence is the author's own analysis or results, read the whole row and section.** Report what points the other way too, and don't recommend a fix on one favourable number.
- **Check each anchor.** "Comment on" is the line where the change you're asking for would be made, and it must be in the diff. It isn't the line where a working check happens to sit, or where a reviewer first noticed the topic.
- **For a test gap you keep, write the fix and run it** (unless the user chose static review only): the fixture rows or assertion to add, as a GitHub `suggestion` block, shown to pass on the current code and to fail when the code is broken. If it isn't worth that, it probably isn't worth raising.

## Phase 6: Check every High finding end to end (always), and get second opinions

Do steps 1–3 and 5 for each High finding before presenting results, and step 4 once for every finding in second-opinion scope, even with no High findings. With a static review (Q2), nothing in this phase runs Hail, Spark or pytest either: steps 2 and 3 are done by reading the code and the CI logs.

1. **Look for reasons it's wrong.**
   - Does other code (upstream, downstream, or in gnomad_methods) already handle it?
   - What did the base branch do? Is this actually new? If releases were cut from the PR branch, also compare against the last release, not only `origin/<base>`.
   - Does the draft comment overstate the problem?
2. **Unless the user chose static review only, reproduce it through the real public functions, chained the way the pipeline chains them** (with Phase 5's `PYTHONPATH`), not only the helper where the bug lives.
   - Reuse test fixtures by importing the test module (add `tests/...` to `sys.path`).
   - Monkeypatch fixture constants to add the case you need.
   - Checkpoint intermediate Tables to `{REVIEW_DIR}/repros/` so a failed later step doesn't redo everything.
3. **Test CI and runtime claims with controlled comparisons**, e.g. the same suite at two heap sizes, or on two Hail versions.
4. **Second opinion (only if the user asked for one).** For each finding in scope, start one fresh agent on a different model from its finder: the user's choice (Fable by default, or Sonnet) for Opus findings, Opus for the rest. Record the result in the ledger; it goes into that finding's "Second opinion" bullet when `REVIEW.md` is written in Phase 7.
   - Launch them all in one message, with `subagent_type: general-purpose`.
   - **Give it the code, not the conclusion.** Include the repo path, the review commit SHA, the file:line and function, and a neutral question about behavior. Don't include the finding, the draft comment, or what you expect. For example:
     > In `get_exomes_observed_and_possible` (`constraint.py:434-541`), what do `observed_variants` and `possible_variants` come out as for an exome variant that has a non-empty filter set and AF 0.2, with `max_af=0.001`? Compare that with an unfiltered variant at the same AF. Trace through any gnomad_methods functions it calls, and answer with file:line evidence.
   - **Then ask whether it's worth raising.** Agreement on the mechanism says nothing about importance. In the same prompt, after the neutral question, ask where the PR description, the docs in the PR and gnomad_methods already cover that behavior, whether anything is wrong on a normal run, and whether a failure would be loud or silent. Don't give it your answers.
   - Point it to the "Hard rules" section of `{REVIEW_DIR}/brief.md`: read-only, no Hail, no GCS.
   - **If it disagrees, re-check the code yourself.** Report the disagreement to the user rather than quietly choosing a side.
   - **If it says the trigger may not occur in real data, go back to Phase 5 question 2.** The finding was ranked before this answer came in, so settle the doubt and rank it again, even when the second opinion agrees on what the code does.
5. **Record in the ledger, for each High finding,** what goes under it in `REVIEW.md`:
   - a "Verified end to end" bullet with the input and the output;
   - a "Correction" bullet if the claim got narrower, along with a rewritten draft comment;
   - a "Severity note" if it's a non-default path or depends on intent.
6. **Say what you couldn't check**, e.g. how many real transcripts are affected, which would need GCS reads. Offer to do it, and ask first.

## Phase 7: Write up

- **First check the user's checkout is unchanged.** Run `git status --short` there and compare it with `{REVIEW_DIR}/checkout_status.txt`. If anything is new, tell the user what and where before anything else, and don't delete it without asking.
- Write `{REVIEW_DIR}/REVIEW.md` using `${CLAUDE_SKILL_DIR}/review_template.md`, with sections High, Medium, Low (grouped by area), Nit, open questions for the author, considered-not-raised, and checked-and-fine.
- Copy the Phase 6 results from the ledger into each finding: verified end to end, second opinion, correction and severity note.
- Every High, Medium and Low finding gets a location, the function name, a short "what", what the author already says about it, and a draft comment. A Nit is one line with its location.
- Mark lines that aren't in the diff, and files the PR doesn't touch (those need a general comment).
- Fill in the "Models" line in the header: the coordinator model, which reviewers ran on which model, and whether a second opinion was run.
- **Chat summary:**
  - one opening line with the counts and the file path;
  - what was run, including the models used;
  - the High and Medium findings in full, one after another, not as a table. For each: what the code does, what goes wrong and when, what the author already says, the request or question itself, the full file path and line, and the full draft comment. Never leave the ask as a label such as "question for the author";
  - the Low and Nit findings as counts plus the main themes;
  - which findings you'd post, which are optional, and which you'd leave out, with one reason each;
  - decisions that belong to the author;
  - what the review left on disk and how big it is, and that you'll clean it up when they say they're done (Phase 8).
- **Give the full file path and line with every draft comment, every time.** If a comment's wording, anchor or priority changes after you've shown it, or a finding is dropped, say so with the old and the new file and line, and print the full comment again. The user may already have pasted the earlier one.
- **If the user chose one finding at a time:** give the opening line, what was run, and the counts, then the first High finding with its full draft comment, and stop. Show the next finding, in ranked order, each time they ask; after the last Medium, offer the Low and Nit findings as a list. With each finding, say whether you'd post it, treat it as optional, or leave it out, and why. Close with the author's decisions and the cleanup offer (Phase 8).

## Phase 8: Clean up (when the user is done)

A review leaves a venv of about 1 GB, git worktrees and scratch copies behind. A worktree is registered in its repo's `.git`, so deleting the directory isn't enough: the entry stays until `git worktree remove` clears it.

- **Don't clean up on your own.** The user keeps reading `REVIEW.md` and asking about findings after the summary. Offer once they say they're done, or when they run `/gnomad-pr-review cleanup`.
- **List what's there first:**
  - the size of `{REVIEW_DIR}` (`du -sh`) and what's in it;
  - every worktree under it, from `git worktree list --porcelain` in the PR repo, in gnomad_methods and in every other repo a worktree was made for;
  - anything the review created outside `{REVIEW_DIR}`: scratch files a reviewer wrote elsewhere, and the refs noted in `{REVIEW_DIR}/ledger.md`. Read the ledger for these, since in a later session you won't remember them, and do it before the directory is deleted;
  - stale worktree entries from earlier reviews: entries in that output with a `prunable` line and a path under a review directory (`/tmp/*_pr*_review*`, which includes a suffixed one such as `..._review_2`, or `/tmp/pr*_review` from before the directory was named by repo; macOS shows both as `/private/tmp/...`). A `prunable` entry anywhere else is the user's own worktree, whose directory was moved or is on a drive that isn't mounted. Don't list it for cleanup.
- **Ask what to do:** clean up and keep `REVIEW.md` (recommended), clean up everything, or leave it. If they keep `REVIEW.md`, ask where to copy it; don't put it inside a repo unless that path is ignored there.
- **Then, in this order:**
  1. Copy out `REVIEW.md` if they're keeping it.
  2. Run `git -C <repo> worktree remove <path>` for each worktree under `{REVIEW_DIR}`. If git refuses because the worktree has changes, stop and tell the user; never use `--force`.
  3. Run `git -C <repo> worktree remove <path>` for each stale review entry you listed, with the path spelled exactly as `git worktree list` prints it; this clears the entry though its directory is gone. If git refuses, leave the entry and tell the user. Never run `git worktree prune`: it acts on the whole repo, so it would also drop the user's own `prunable` entries.
  4. Delete `{REVIEW_DIR}`.
  5. Delete the files and refs from outside `{REVIEW_DIR}` that the user agreed to, naming each one.
- **Only remove what a review created.** Never touch the user's branches, their own worktrees, or a `/tmp/*_pr*_review*` directory they didn't pick.
- Finish with one line on what was removed and what was kept, with the path of the kept `REVIEW.md`.
