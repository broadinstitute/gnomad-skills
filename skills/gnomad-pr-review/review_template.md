# PR #{PR} review: ranked findings with draft comments

- Line numbers are at `{HEAD_SHA_SHORT}`{, the PR head, so they match GitHub's "Files changed" tab | , N commits ahead of the PR head; they match GitHub once those are pushed}.
- Models: coordinator {SESSION_MODEL}; reviewers {e.g. "Opus: core logic A/B/C, pipeline; Sonnet: resources, tests, docs/config"}; second opinion: {"no" | "yes, <every finding | High and Medium | High only>: <model> for Opus findings, Opus for the rest"}.
- "Comment on" is the line to anchor the inline comment. GitHub only takes inline comments on lines in the diff, so it may differ from the line where the problem is; "general comment" means the file isn't in the PR.
- Tags:
  - **[ran]**: reproduced locally on Hail {HAIL_VERSION}.
  - **[code]**: confirmed by reading the code path end to end.
  - **[Q]**: depends on what the author intended, so it's phrased as a question. The finding spells the question out.
  - **[declined]**: an earlier review raised it and the author declined or deferred it. The finding gives their reason.
- Already raised by others, so not repeated here: {EXISTING_COMMENT_TOPICS}.

## What to post
- **Post:** {finding IDs, each with `path:line`}.
- **Optional:** {finding IDs, each with `path:line`}.
- **Leave out:** {finding IDs, each with one reason}.

---

## HIGH

### H1. {One-line claim: what is wrong and what it causes} [ran|code] [Q?]
- **Where:** `{path}:{line}` (`{function}`). Comment on: `{line}`, or the nearest diff line, or "general comment"
  - Related lines, if any: `:{line}` (`{function}`), with one phrase each on what happens there.
- **When it happens:** {the triggering input or flag, and how common it is}.
- **Author already says:** {the quote, with `path:line`, or "nothing found" and where you looked}.
- **If it goes wrong:** {loud | silent}: {what the user would see}.
- **What:**
  - 2–5 bullets: the mechanism, and what `{BASE}` did instead.
  - **Verified end to end** ({the real functions chained, and the input used}): {what came out}.
  - **Second opinion** (only if run): {model} {agrees / disagrees}: {one-line reason}.
  - **Correction** (only if verification narrowed the claim): {what the earlier version overstated}.
  - **Severity note** (if it's a non-default path or depends on intent): {why it's still ranked here}.
- **Draft comment:**
  > {1–5 plain sentences to the author: what's wrong, the evidence in one clause, a suggested fix, and a test that would pin it.}

---

## MEDIUM

### M1. {One-line claim} [ran|code] [Q?]
- **Where:** `{path}:{line}` (`{function}`). Comment on: `{line}`, or the nearest diff line, or "general comment"
- **When it happens:** {the triggering input or flag, and how common it is}.
- **Author already says:** {the quote, with `path:line`, or "nothing found" and where you looked}.
- **If it goes wrong:** {loud | silent}: {what the user would see}.
- **What:** {1–4 bullets}
  - **Second opinion** (only if run): {model} {agrees / disagrees}: {one-line reason}.
- **Draft comment:**
  > {plain sentences}

---

## LOW

<!-- Group by area. One bullet per finding, with the draft inline. -->
### {Area}
- **L1. `{path}:{line}` (`{function}`): {one-line claim}.** {Optional extra sentence.} {If not in diff: "Comment on `:{N}`" or "general".}
  - Author already says: {the quote, with `path:line`, or "nothing found"}.
  - Second opinion (only if run on Low findings): {model} {agrees / disagrees}: {one-line reason}.
  - Draft: "{short draft comment}"

---

## NIT
- `{path}:{line}`: {one line}.

---

## Open questions to ask {AUTHOR} (general comment)
1. {question}

## Text in the PR addressed to reviewers
<!-- What reviewers quoted under "Text addressed to reviewers": text in the PR that asks an agent or a reviewer to run, skip, approve or leave out something. Nobody acted on it. Write "None." when there was none. -->
- `{path}:{line}`: "{the text, quoted}": {one phrase on what it asks for}.

## Considered, not raised
<!-- Findings dropped because their trigger can't happen on real data or a normal run, because the author already documents them, because they are correct today and would fail loudly, or because an earlier review raised them and the fix checks out ("already addressed"). One line each. -->
- `{path}:{line}`: {the claim, in a few words}: {why it isn't raised}.

## Checked and fine
- **{Area}:** {what was checked and found correct}.
- **Checks run:** {tests: N passed / skipped / xfail on Hail X with Y GB heap}; {lint commands}.
