---
name: commit-gate-guard
description: Pre-commit review gate. Reviews everything changed since the last recorded review — not just the staged diff. With review-all installed it runs `/review-all gate --fix`, which fixes CRITICAL/IMPORTANT/DEBT findings and reviews the edits; otherwise one read-only agent reviews. Blocks the commit while a finding stays open. Use before `git commit`, after applying a fix. Projects add their own runtime/browser checks on top.
---

# Commit Gate-Guard (generic)

A pre-commit **review** gate. You do NOT commit, amend or push. Source is edited only by
`/review-all gate --fix` (step 3a), never by hand from here. Return a one-line verdict with
evidence.

## Why this exists

A full multi-agent review (`/review-all` or equivalent) only ever sees the code as it was
*when it ran*. The fixes written **in response to** its findings, and everything committed
after it, are reviewed by nothing.

That gap ships bugs. Measured case: a review found a real issue, the fix for it
introduced a `||` chain where a creation-only condition silently overrode an update rule,
and it reached the merge request. Typecheck, lint, the browser check and the whole spec
suite were green — because the specs were written by the same author, in the same pass, under
the same wrong assumption. A human reviewer caught it afterwards.

So: **review the delta since the last review, every time, before committing** — and when the
review fixes something, review that fix too. This closes the window a review structurally
cannot see: its own aftermath.

## Procedure

### 1. Stage first

`git add` the intended files. The gate fingerprints `git diff --cached`, so the staged set
must match exactly what will be committed. Re-staging after a PASS invalidates the marker.

### 2. Resolve the review baseline

In order:

1. `.claude/.commit-gate/last-review` — the sha this gate last reviewed. Normal case.
2. Absent → the merge-base with the default branch
   (`git merge-base HEAD "$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || echo origin/main)"`).
   First run on a branch reviews the whole branch, which is the honest default.
3. A backport (cherry-pick onto a release branch) → `git diff --cached` alone, and only when a
   conflict was edited: the change was reviewed on its own branch, and the merge-base with the
   default branch would pull in the whole release line. Run the gate before
   `git cherry-pick --continue` or `git merge --continue`: the hook only sees `git commit`.
4. Detached/shallow/no upstream → fall back to `git diff --cached` alone and **say so** in the
   verdict, so the reader knows the scope was narrowed.

The delta is then everything between the baseline and the about-to-be-committed state:

```sh
git diff "$BASELINE" > /tmp/commit-gate-delta.diff        # commits since baseline + working tree
git diff --cached >> /tmp/commit-gate-delta.diff          # ensure staged-only changes are included
```

Do not anchor the baseline on a review tool's findings log. A run that finds nothing writes
nothing, so "no entry" and "never ran" are indistinguishable — the marker below is what makes
this reliable.

### 3. Review the delta

Skip **only** when the delta touches no code (docs, `*.md`, `.claude/`, config-only). Say
`review: N/A (no code in delta)` and go to the marker.

Which review runs depends on what is installed:

```sh
grep -ls 'gate --fix' ~/.claude/plugins/cache/*/review-all/*/skills/review-all/references/phase-gate.md \
                      ~/.claude/skills/review-all/references/phase-gate.md
```

- A file is listed → **3a**.
- Nothing is listed (review-all is absent, or older than 0.14.0) → **3b**. Say `single-pass
  fallback` in the verdict.
- You are a subagent, so you cannot spawn agents → do the pass of **3b** yourself, with the same
  brief, and say `single-pass fallback, by this agent` in the verdict.

#### 3a. `/review-all gate --fix`

1. **Check that the working tree holds what will be committed.** The review reads the index, which
   is what the commit takes. The fixes are written to the working tree, and step 4 stages whole files.

   ```sh
   cd "$(git rev-parse --show-toplevel)"
   git diff --cached --name-only -z "$BASELINE" |            # baselines 3 and 4: leave "$BASELINE" out
     xargs -0 -r git --literal-pathspecs diff --name-only --
   ```

   Any file printed carries unstaged edits → FAIL and name it: stage the edits that belong to the
   commit, stash the others. This is also what stops a second run after a FAIL, when the fixes of
   the first one were left unstaged. A fix left unstaged in a file outside the delta is not stopped
   here; the review reads the index, so it does not count that fix as made.

   Then **record the index, and the unstaged edits of the other files**, so that the gate's own can
   be told apart:

   ```sh
   cd "$(git rev-parse --show-toplevel)"
   git diff --name-only -z | xargs -0 -r sha256sum > "$(git rev-parse --git-dir)/commit-gate-unstaged"
   git diff --cached | sha256sum > "$(git rev-parse --git-dir)/commit-gate-staged"
   date -u +%FT%TZ
   ```

2. **Run the `review-all` skill from this session** (`review-all:review-all` for the plugin) with
   the arguments `gate --fix since <baseline sha> --staged`. With baselines 3 and 4 (staged diff only) they are
   `gate --fix --staged`. Two things to carry into that run:
   - its `brief` slot also states **what changed and why, and the invariant the change is meant to
     hold**; where a boolean condition, a guard or a precedence chain changed, it asks for the
     **truth table over every input dimension**, and for the cell that breaks;
   - its Tests gate is recorded as `SKIP(pre-push hook)` — see *Rules*.

   Typecheck and lint run on the working tree, unstaged edits of other files included. When the
   list recorded in 1 is not empty, name those files in the verdict.

   It applies every CRITICAL, IMPORTANT and DEBT finding, reviews the edited files, and stops
   after at most two fix rounds. It never commits, stages or asks. Its last step ends the review,
   not this gate: go on with 3.
3. **Read the verdict file**, `<repo-root>/.claude/review-all/gate-verdict.json` unless
   `gateVerdictFile` in the repository's `.claude/review-all.json` names another. It counts only
   when `generated_at` is later than the time printed in 1 and `severityFloor` is `debt`. Anything
   else is an older file, or an older review-all that ignored `--fix`: use 3b.
4. **`pass: true`** → stage the gate's edits, or the commit would leave them behind:

   ```sh
   cd "$(git rev-parse --show-toplevel)"
   git diff --cached | sha256sum | cmp - "$(git rev-parse --git-dir)/commit-gate-staged"
   git diff --name-only -z | xargs -0 -r sha256sum |
     diff "$(git rev-parse --git-dir)/commit-gate-unstaged" -     # '>' lines: edited since step 1
   ```

   - `cmp` prints a difference → something was staged while the gate ran, and nobody reviewed it: FAIL.
   - A path on a `<` line, alone or with a `>` line, carried unstaged edits of its own before the
     gate, and they changed → do not stage it; FAIL and name it.
   - A path on a `>` line only, that is the file (or the `--path`) of a finding this run marked
     `applied` → `git add` exactly those paths.
   - Any other path on a `>` line was edited by something else while the gate ran (a formatter, a
     lint command that rewrites, the user) → do not stage it; FAIL and name it.

   Then run the check of 1 again: it must print nothing, or the commit does not hold the reviewed
   code → FAIL. Fixes can land in a file of an earlier commit of the delta; name every file you
   staged in the verdict. When the fixes undid the whole change, `git diff --cached --quiet`
   succeeds: say that there is nothing left to commit.
5. **`pass: false`** → FAIL, listing `blocking[]`: these are the findings the gate could not fix
   (cross-file, a new file needed). `action: rerun` means that the review itself is incomplete:
   FAIL, and run it again. The edits it did make stay in the tree, unstaged: whoever runs the gate
   again first stages the ones they accept and restores the others. A finding the user decides to
   leave as it is: record it as `phase-gate.md` says (*Accepting a finding*), then run the gate again.

#### 3b. Fallback: one read-only pass

Spawn **ONE** `general-purpose` agent with an explicit `model: opus` (the Refuter role, scoped
to the diff; it reviews and runs no tests — those belong to the pre-push hook) —
one pass, no verifier fan-out, no multi-axis spawn. It edits nothing.

Give it:
- If the **review-all** companion plugin is installed, its bugs persona plus shared rules:
  `~/.claude/plugins/cache/*/review-all/*/skills/review-all/agents/02-bugs-security.md` and
  `.../agents/_shared.md`. Resolve the glob before spawning; do not assume the path exists.
- Otherwise, inline this brief: *report only defects you can trace to a specific `file:line`
  in the delta, with the failing input; severity CRITICAL / IMPORTANT / DEBT / SUGGESTED /
  QUESTION; state a claim class and do not rank a runtime/data/rendering claim above QUESTION
  when you hold only a static proof; skip anything pre-existing, pedantic, linter-catchable, or
  already handled elsewhere.*
- The diff file, and the working tree as the reviewed state.
- **What changed and why, and the invariant the change is meant to hold.** A reviewer that does
  not know the intended contract cannot recognise a violation of it. This single sentence is the
  difference between a useful pass and a noise generator.
- Where the change touches a boolean condition, a guard, or a precedence chain: ask explicitly
  for the **truth table over every input dimension**, and for the cell that breaks. That is the
  class of bug this gate exists to catch.

**FAIL on any CRITICAL or IMPORTANT finding.** DEBT / SUGGESTED / QUESTION are reported in the
verdict but do not block — the caller decides. (3a also blocks on DEBT, because it can fix it.)

Re-running after a fix made by hand is expected: the diff changed, so the marker is stale
regardless.

### 4. Project-specific gates

If the repository defines further checks (runtime/browser behaviour, a payload shape, a
migration), run them now. A project skill of the same name overrides this one — see
*Composition* below.

### 5. Verdict and marker

On PASS, write both markers, after the last `git add` of step 3a. Anchor them on the **repository root**, never on the current
directory — the hook resolves the same root, and the two halves must land on the same
directory or the gate blocks a commit it already passed:

```sh
GATE="$(git rev-parse --show-toplevel)/.claude/.commit-gate"
mkdir -p "$GATE"
git diff --cached | sha256sum | cut -d' ' -f1 > "$GATE/last-pass"
git rev-parse HEAD                            > "$GATE/last-review"
```

> Writing these cwd-relative is the one mistake that breaks the gate quietly. In a monorepo the
> gate usually runs from a sub-project while the commit runs from the root, so `mkdir -p
> .claude/.commit-gate` creates a *second* gate directory the hook never reads. `last-pass` only
> over-blocks that way — the sha cannot collide — but a stale nested `last-review` silently
> **shrinks** the next delta review, which is the failure the gate exists to prevent. One gate
> directory per repository, at its root.

That is `<repo-root>/.claude/.commit-gate/last-pass` and
`<repo-root>/.claude/.commit-gate/last-review` — the two paths the hook reads.

`last-pass` is what the PreToolUse hook compares against the staged diff. `last-review` is the
baseline for the *next* run — write it only on PASS, so a blocked commit does not silently
shrink the next delta.

> `last-review` records the pre-commit `HEAD`, so the next run re-includes the commit you are
> about to make. That is deliberate: it is one already-reviewed commit, and it keeps the baseline
> correct without the gate needing to know the sha of a commit that does not exist yet.

Return exactly one line:

- `PASS — review: <clean | N fixed and staged: <files> | N low-tier noted> (delta <baseline-short>..HEAD, <N> files)`
- `FAIL — review; <severity> <file:line> <one-line finding>; <what to fix>`

Never PASS with the review skipped on a code delta. When in doubt, FAIL — a blocked commit is
cheap; a logic bug that reaches a merge request costs a review round and a context switch.

## Composition with a project gate

A repository may ship its own `commit-gate-guard` skill with project-specific checks. The
project skill wins on name collision. Keep the split along this line:

| Belongs here (generic) | Belongs in the project skill |
|---|---|
| Baseline resolution, delta assembly | Which pages/flows to exercise |
| The review of the delta, and staging its fixes | Dev-server command, port, credentials |
| Marker files and their meaning | Framework-specific error signatures |
| PASS/FAIL contract | Payload/response shape assertions |

A project skill should state that it runs this review step too, rather than silently dropping it.

## Enforcement hook (opt-in per repository)

`hooks/commit-gate-check.sh` blocks `git commit` when the staged diff does not match
`last-pass`, **or while a tracked verification run is still alive**. It is **opt-in**: it
exits 0 unless `.claude/.commit-gate/` exists at the repository root (or, as a fallback, at a
workspace root above it), so installing the plugin never blocks commits in repos that do not use
the gate.

Enable it in a repo with (from anywhere inside the working tree):

```sh
mkdir -p "$(git rev-parse --show-toplevel)/.claude/.commit-gate"
```

### In-flight verification

A gate proves nothing until it exits. The hook therefore refuses a commit while any of these
PID files names a live process:

- `.claude/.commit-gate/inflight/<kind>.pid` — write one from whatever launches your gates.
- `$RUN_TRACKED_DIR/run-tracked-<kind>.pid` (default `/tmp`) — the `bg-watch` skill's
  convention, honoured when that skill is installed.

Kinds beginning `dev` or `serve` are long-lived servers, not verification, and never block.
A PID file whose process is gone is stale and does not block either — delete it. No PID
files means nothing to wait for, so this stays invisible in repos that do not use it.

This closes the same hole the marker closes, one step earlier: `last-pass` proves a review
ran, and this proves the run it depended on actually finished.

## Rules

- No commit, no amend, no push, and no source edit of your own: a finding `gate --fix` could not
  fix goes back to the caller. Writing the two marker files and staging the gate's own edits is
  permitted.
- 3a runs the axes `gateAgents` names in the repository's `.claude/review-all.json` (review-all
  0.15.0 or later), each only when the delta holds files for it: one to four agents with
  `["02-bugs-security", "06-security-deep-dive", "08-test-quality", "09-api-contract"]`. Without the
  key it runs every axis on every commit, six to ten agents. Add a verifier per agent that found
  something, and a second, smaller review when something was fixed. An unchanged delta resumes
  instead of re-running. `skipAgents` drops an axis everywhere.
- This gate does not replace the full review of the branch, `gate --fix --full vs origin/<target>`,
  once before the merge request. Do not run that one per commit.
- Cite evidence: `file:line` and the failing input, never "looks wrong".
- Run no test suite here: the review stays on commit, tests run in the pre-push hook. If the
  repository's pre-push hook runs no tests, say so in the verdict — never fall back to running
  them at commit.
