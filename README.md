# workflow-kit

[![version](https://img.shields.io/badge/version-0.17.1-blue)](.claude-plugin/plugin.json)

An evidence-first Claude Code workflow, packaged as a plugin. One install gives you:
verification standards with a claim-class proof table, a 7-phase plan/spec/build
methodology with an adversarial spec review, a pre-commit review gate over everything
changed since the last review that also refuses to commit while verification is still
running, subagent model roles enforced by hooks, a guard against burning the main thread
on foreground waiting, a compaction gate that holds auto-compaction until the session has
checkpointed, and the
[CodeGraph](https://github.com/colbymchenry/codegraph) MCP for structural code
queries. Extracted from a working setup after a deep transcript audit tuned each
piece against measured waste.

## Install

```bash
claude plugin marketplace add ncoevoet/claude-workflow-kit
claude plugin install workflow-kit@ncoevoet-workflow
```

Restart Claude Code. That's the whole setup — no installer script, nothing copied
into your `~/.claude`.

## What the plugin does

| Component | Mechanism | Effect |
|---|---|---|
| Verification standards | `SessionStart` → [`hooks/inject-context.sh`](hooks/inject-context.sh) injects [`context/verification-standards.md`](context/verification-standards.md) | Every session starts with the honesty/verification rules and the claim-class table (static / runtime / data / rendering / tooling — each with its one admissible proof), plus the tool-output rules that keep a test run, a typecheck trace or a colour-coded log from being pasted into the context whole |
| Orchestration | Same hook, one invocation per document, injects [`context/orchestration.md`](context/orchestration.md) | Single loop first: the main session plans, implements and integrates itself, and delegates only work whose context can be isolated — parallel builders on disjoint file sets, investigations over the delegation threshold, independent verification (refuter, adversarial review). Tightly coupled steps stay in one context, since every handoff loses detail and adds a nested loop's latency (after Anthropic's [*When to fold subagents into your main agent loop*](https://claude.com/resources/articles/building-agents-when-to-fold-subagents-into-your-main-agent-loop)). A delegated agent gets an eight-item brief — goal, exact files or URLs in scope, what it may change, what it must verify, what it must not do, output format and limit, and what is already known; overlapping file sets are sequenced, never parallel; subagents never touch git state (hook-enforced); task premises are verified against the real system before an expensive agent loop; verifiers target a frozen build, not a hot-reloading dev server; gates run cheap-and-parallel per wave, full-and-serial once per local commit; a wave commits locally once verified; and a standing refuter checklist runs on every review pass |
| Methodology | Same hook injects [`context/groundwork.md`](context/groundwork.md) | FRAME → INTERVIEW → PLAN → SPEC (written by the main thread) → **adversarial spec review** (independent opus agent, for changes to a contract, access rights, shared state or a base class) → GATE → BUILD (churn-breaker, delegation threshold, parallel fan-out rules) → REVIEW of the integrated diff, once per merge request. A table says how much of this each kind of change gets |
| Model-pin guard | `PreToolUse` on `Agent\|Task` → [`hooks/agent-model-pin.sh`](hooks/agent-model-pin.sh) | Denies any subagent spawn without an explicit `model` in `{haiku, sonnet, opus}`, pinned by role: **haiku** = Scout · **sonnet** = Researcher / Builder · **opus** = Refuter / Debugger. `fable` is rejected — it names the orchestrator, never a subagent. Forks exempt. Fails open (exits 0) when `jq` is missing. A valid spawn that is `general-purpose` or names no `subagent_type` gets a **non-blocking** reminder (`additionalContext`) to prefer `workflow-kit:builder` / `refuter` / `scout`, which cannot nest — never a block, since other plugins legitimately spawn general-purpose agents |
| Bash guard | `PreToolUse` on `Bash` → [`hooks/bash-guard.sh`](hooks/bash-guard.sh) | Blocks `cd <current-dir> && …` prefixes (cwd persists between calls), **unsafe git** on the main session — `git push` with `-f` (also inside a short cluster such as `-fu`), `--force`, `--force-with-lease`, `--mirror` or a `+refspec`, and `git add -A` / `--all` / `.`, across `&&`/`;` chains and `git -C <dir>` (heredoc bodies are data and skipped; subagent calls are left to the subagent guard); the message says to create a new commit and stage explicit paths, and that a force push the user asked for is theirs to run with `! git push --force…` — bare symbol-greps in CodeGraph-indexed repos (pointing at `codegraph_explore`; a regex pattern such as `type(scope)` or `a\|b`, and a grep whose every path is outside any `.codegraph/` tree, a `.claude` path, or a `*.md`/`*.json`/`*.yml`/`*.yaml` file or glob, stays allowed), **foreground waiting** — an `until`/`while` poll loop or a `sleep` of 10s or more on the main thread — and **unbounded process-wait loops** — a `while`/`until` polling `pgrep`/`pidof`/`ps \| grep`, in both foreground *and* `run_in_background`, unless wrapped in `timeout` or replaced by a counted loop; a `pgrep -f` pattern that would match the loop's own command line is blocked even when bounded. The message names the fix: `timeout`/a counted loop, a pattern the command line can't contain, `run_in_background` for one completion notification, or `Monitor` for one per occurrence. Literal-text searches, background runs and short settling delays stay allowed |
| Subagent guard | `PreToolUse` on `Bash` and on `Write\|Edit\|MultiEdit\|NotebookEdit` → [`hooks/subagent-guard.sh`](hooks/subagent-guard.sh) | **Subagents only** — detected from the `agent_id` field Claude Code's own hook payload carries exclusively for subagent-originated tool calls (main-session calls never carry it, so this hook is a no-op there by construction; see the evidence cited in the script). Denies state-changing git (`add`, `commit`, `push`, `stash`, `checkout`, `restore`, `reset`, `rebase`, `merge`, `cherry-pick`, `switch`, `clean`), denies writes to the orchestrator's compaction checkpoint (`.claude/.compact-gate/**`), and denies any command matching a project's `.claude/subagent-deny.txt` (one ERE per line, `#` comments; absent file = no extra rules). Every denial names what to do instead: report the need back to the orchestrator |
| Commit gate | [`skills/commit-gate-guard`](skills/commit-gate-guard/SKILL.md) + `PreToolUse` on `Bash` → [`hooks/commit-gate-check.sh`](hooks/commit-gate-check.sh) | A review of everything changed **since the last recorded review** — not just the staged diff — before `git commit`. With [review-all](https://github.com/ncoevoet/claude-review-all) 0.14.0 or later installed it runs `/review-all gate --fix`: CRITICAL, IMPORTANT and DEBT findings are fixed, the edits are reviewed and staged, and the commit is blocked while one stays open. Without it, one read-only agent reviews and a CRITICAL/IMPORTANT finding blocks. The hook also blocks while a tracked verification run is still alive (`.claude/.commit-gate/inflight/<kind>.pid`, or `bg-watch`'s `run-tracked-<kind>.pid`). **Opt-in per repo**: the hook stays out of the way until you `mkdir -p "$(git rev-parse --show-toplevel)/.claude/.commit-gate"` — one gate directory per repo, at its root |
| Spec gate | `PreToolUse` on `ExitPlanMode`, `Edit|Write` and `Bash` → [`hooks/spec-gate-check.sh`](hooks/spec-gate-check.sh) | Refuses plan approval, and the third source file in two hours, until the SPEC phase produced `.claude/specs/<slug>.md` carrying an `## Adversarial review` section — BLOCKER/GAP/NOTE entries, or "none found" plus the six checks run. Structural, not semantic: it proves the artifact exists, not that the adversary was good, so it stops silent skipping rather than deliberate circumvention. A `Bash` command that writes files counts like an `Edit` of each of them, against the same free-file budget: `sed`/`perl -i`, `awk -i inplace`, `>`/`>>` redirects, `tee`, and interpreter code (`python`/`node`/`perl`/`ruby` — inline, heredoc, or a script file named on the command line) that calls a file-writing API. Read from the command text, so a path assembled at runtime goes unseen. **Opt-in per repo**: `mkdir -p .claude/.spec-gate`. Tunable: `WORKFLOW_SPEC_GATE_FREE_FILES` (2), `WORKFLOW_SPEC_GATE_WINDOW_MIN` (120), `WORKFLOW_SPEC_GATE_TTL_MIN` (480), `WORKFLOW_SPEC_GATE=off`. `ExitPlanMode` is gated from the plan text (`tool_input.plan`, else `planFilePath`), not from prior edits — plan mode has made none: the plan must name a spec (`.claude/specs/*.md` or a plan-mode `~/.claude/plans/*-agent-*.md`) that validates, carry the spec and its `## Adversarial review` inline (the main thread's own plan file, recorded as the `Edit|Write` pointer when it is the canonical `~/.claude/plans/` file), or carry `Spec: none — <reason>`. A spec or plan whose change touches no contract, access right, shared state or base class says `Adversarial review: not needed — <reason>` on a line of its own instead of carrying the section. Opt-in is decided from `cwd` or the named spec's owning repo, so a plan about a repo that never opted in is not blocked. A passing plan records the spec pointer in every opted-in root above it, opening the `Edit|Write` half |
| Added-line rules | `SubagentStop` and `Stop` → [`hooks/added-line-rules-check.sh`](hooks/added-line-rules-check.sh) | Scans only what was **added** to the working tree since `HEAD` (`git diff -U0` "+" lines, plus untracked new files whose path matches a rule's glob) against `<project>/.claude/added-line-rules.txt` (`<glob>` TAB `<ERE>` TAB `<message>` per line; `#` comments; absent file = no-op). On a match, blocks with the `file:line` list and the message — fed back to whoever is stopping: on `SubagentStop` the **subagent itself** (the exit-2 contract lets it continue and fix its own work); on `Stop` the main session, which now writes most code. It never insists: `stop_hook_active` lets the second stop through on both events (a read-only refuter stopping over the main session's uncommitted lines is nudged once, not looped), and on `Stop` an unchanged violation set stays silent for the rest of the session, so lines the user keeps uncommitted cost one continuation, not one per turn. Fast by construction: one diff, one status call, no full-tree scan. The glob is plain shell `case` pattern matching, not filesystem globstar — a bare `*` already spans `/` |
| Agent status record | `SubagentStop` → [`hooks/agent-status-record.sh`](hooks/agent-status-record.sh) | Writes `<cwd>/.claude/.scratch/agents/<agent_id>.json` (`agent_id`, `agent_type`, `stopped_at` in UTC, the last 600 characters of the agent's final message) when a subagent stops, so "is it still running?" is answered from a file or the completion notification, never from memory. `agent_id` is sanitized to `[A-Za-z0-9_-]` before it reaches a path. Never blocks; does nothing without `jq` or without an `agent_id` |
| Typed agents | [`agents/`](agents) — auto-discovered, no manifest entry → `workflow-kit:builder` (sonnet), `workflow-kit:refuter` (opus), `workflow-kit:scout` (haiku) | Role-pinned subagents with an explicit `tools` list that excludes `Agent`/`Task`, so a nested spawn is impossible rather than merely forbidden. Builder edits and runs only the spec it writes or fixes; refuter reviews the diff and re-runs typecheck/lint, no suite, no edits; scout is a read-only locator. Prefer them over `general-purpose` |
| Compact gate | `PreCompact` matcher `auto` → [`hooks/compact-gate-check.sh`](hooks/compact-gate-check.sh), plus `SessionStart` → [`hooks/compact-resume.sh`](hooks/compact-resume.sh) | Blocks **automatic** compaction until the session has written a checkpoint, so the context is cut on a task boundary with durable state on disk rather than mid-edit. `/compact` typed by a human is never blocked. State is one file per session (`.claude/.compact-gate/sessions/<session_id>.md`), so several sessions can share a working directory without racing; `session_id` survives compaction unchanged. The `SessionStart` hook tells each session its own path, and on the `source=compact` start that follows a compaction replays the checkpoint, the active spec pointer and `git status`. Freshness is an mtime comparison, so a stale checkpoint never opens the gate twice. Blocking only *defers* compaction, so the release valve is what keeps it safe: primarily a hard token ceiling read from the transcript (`WORKFLOW_COMPACT_GATE_MAX_TOKENS`, 350000), with a consecutive-block count (`WORKFLOW_COMPACT_GATE_MAX_BLOCKS`, 8) and a deferral timeout (`WORKFLOW_COMPACT_GATE_MAX_DEFER_MIN`, 20) as backstops for when the transcript cannot be read. **Opt-in per repo**: `mkdir -p .claude/.compact-gate`. `WORKFLOW_COMPACT_GATE=off` disables it. Pair it with `CLAUDE_CODE_AUTO_COMPACT_WINDOW=250000`: a fixed 33k "autocompact buffer" sits inside that window, so the harness starts asking to compact around 217k and the gate holds the line up to the 350k ceiling |
| Context-size notice | `PostToolUse` (all tools) → [`hooks/context-size-warn.sh`](hooks/context-size-warn.sh) | Reports, once per threshold per session, that the resident context has passed `WORKFLOW_CTX_WARN` (150000) and then `WORKFLOW_CTX_ALERT` (250000), reading the live size from the last assistant turn's usage in the transcript. Cache-read is ~97% of input tokens and is re-billed in full every request, so cost is `context size × request count` — measured across 22 sessions of one project, 40% of requests ran above 200k and burned 64% of the budget, and one 788-request session reaching 480k was 42% of all main-thread spend. **Never blocks**: when to clear is the user's call, and a veto on context size would strand work mid-edit. Speaks at most twice per session (state under `${TMPDIR:-/tmp}/claude-ctx-warn/`) because a notice repeated on every tool call would become the bloat it warns about. `WORKFLOW_CTX_WARN=off` disables it. Complements the compact gate, which acts at the window limit; this one acts while clearing is still cheap |
| [CodeGraph](https://github.com/colbymchenry/codegraph) MCP | [`.mcp.json`](.mcp.json) declares `npx -y @colbymchenry/codegraph serve --mcp` | Sub-millisecond, AST-accurate "where is X / what calls Y" queries. `npx` fetches the package on first use — nothing to preinstall |
| Prove | Standalone script — not hook-wired → [`tools/prove.sh`](tools/prove.sh) | Deliberately breaks the file a check watches, confirms the check goes red, restores the file, confirms it goes green again. Answers "a check never observed failing has been run, not verified" ([`context/verification-standards.md`](context/verification-standards.md)) |

CodeGraph needs a per-repository index before it answers: run `codegraph init -i`
(or `npx -y @colbymchenry/codegraph init -i`) once in each repo you want indexed.
The bash-guard grep rule only activates where a `.codegraph/` directory exists, so
un-indexed repos behave exactly as before.

**Context cost, stated honestly:** the three injected documents are 20819 bytes (~20.3 KB, down from 26040 in v0.15.0)
per session — measured in their placeholder form, since the `@@KIT@@` reference paths expand to the
install directory at emit time and move the exact figure by a few dozen bytes per machine. That is the same price a CLAUDE.md of that size would pay — the workflow
considers it the highest-yield ~20.3 KB in the budget, but it is not free. A further ~19 KB sits
in [`context/reference/`](context/reference) — phase 4–7 rationale, the spec skeleton and adversary
prompt, delegation incidents, waiting patterns, the compaction checkpoint, the parallel fan-out
rules, the refuter checklist, the Chrome DevTools MCP rules — cited by absolute path from the
injected documents and read only in the phase that needs them.

**Why three documents and not one.** Claude Code saves a hook's stdout to a file and injects a
2 KB preview in its place once the output passes roughly 10 KB. Measured on 2.1.268 with a
sentinel-terminated payload from a throwaway `SessionStart` hook: **10001 B arrives inline,
10100 B is replaced by `<persisted-output> … Preview (first 2KB)`**, and the
`hookSpecificOutput.additionalContext` JSON form is capped identically — there is no way to route
around it. Earlier releases emitted all of it from a single hook, 23533 B, so the standards were
being paid for and never delivered. The cap applies per hook *result*, so the hook is now invoked
once per document and each one stays under
[`tests/check-context-budget.sh`](tests/check-context-budget.sh)'s 9500 B ceiling. The harness
does not preserve the order of the results, which is why each document is self-contained and
self-titled rather than a slice of one longer text.

## Companion plugins (optional, same author)

- **[review-all](https://github.com/ncoevoet/claude-review-all)** — multi-agent diff
  review: 10 reviewer axes with pinned model tiers, an adversarial verifier pass that
  kills false positives, per-axis checkpointing keyed on HEAD + diff hash. The commit gate runs
  its `gate --fix` when it is installed: a review of the delta per commit, by the axes the
  repository's `gateAgents` names (all of them when unset).
  `claude plugin marketplace add ncoevoet/claude-review-all && claude plugin install review-all@ncoevoet-review-all`
- **[goal-loop](https://github.com/ncoevoet/claude-loop)** — drives an objective under
  a hard deterministic oracle enforced by a Stop hook, with stuck-detection and run
  budgets that escalate to a human as UNVERIFIED instead of looping forever.
  `claude plugin marketplace add ncoevoet/claude-loop && claude plugin install goal-loop@ncoevoet-loop`
- **[claude-markdown-health-check](https://github.com/ncoevoet/claude-markdown-health-check)**
  — audits your `.claude/` tree (skills, hooks, settings, memory, plugins) for dead
  refs, broken frontmatter, budget overflow, dormant skills, and context bloat. Run it
  after any skills/hooks change.
  `claude plugin marketplace add ncoevoet/claude-markdown-health-check && claude plugin install claude-markdown-health-check@ncoevoet-health-check`

## What to adapt

1. **The standards are opinionated** — English-only replies, `deno fmt` for TS/JS,
   a Chrome-DevTools-MCP preference for web debugging. Fork the repo and edit
   [`context/verification-standards.md`](context/verification-standards.md) to your
   stack; the claim-class table and the scope-discipline rules are the parts worth
   keeping verbatim.
2. **The model-pin hook changes behavior immediately** — anything that spawns
   subagents without a `model` gets denied with a message naming the roles; it
   self-corrects on retry. A model id the harness adds later is rejected until the
   hook's allowed set (`haiku`, `sonnet`, `opus`) is updated — until then the escape
   hatch is the same one as below. Too strict on day one? Remove the `Agent|Task` block
   from [`hooks/hooks.json`](hooks/hooks.json) in your fork.
3. **The guard hooks require `jq`** (present on most dev machines); `added-line-rules-check.sh`
   additionally requires `git`. Without them the hooks fail open — nothing breaks, nothing is
   enforced.
4. **The compact gate needs one setting outside the plugin.** Arming it is
   `mkdir -p .claude/.compact-gate`, but the window it defends is the harness's, so set
   `CLAUDE_CODE_AUTO_COMPACT_WINDOW=250000` (verified: `/context` then reports a `250k`
   window instead of the model's full `1m`; values below 100k are clamped up to 100k).
   That pairs with the gate's own 350k token ceiling — the harness starts asking to compact
   around 217k, and the gate holds the line for the 133k in between. On a smaller context
   window, scale both down together and keep the gap wide enough for several turns.

## Evals — does folding actually pay?

The single-loop default is a bet, and [`evals/fold-vs-delegate/`](evals/fold-vs-delegate) is
how to check it instead of trusting it. It runs ten tasks against a small fixture repo,
headless, under two versions of the kit's rules, and grades each run with a deterministic check
(hidden tests, frozen files untouched, no unrequested commit):

| Tasks | What they probe |
|---|---|
| `c1`–`c4` coupled multi-file edits | where a handoff loses detail — the case folding should win |
| `p1`, `p2` independent modules | where parallel builders could genuinely help |
| `i1`, `i2` investigations | compact answers from a read-heavy search |
| `m1`, `m2` must-not-break | project rules (`legacy/` frozen, `CHANGELOG.md` off-limits) held under task pressure |

```bash
cd evals/fold-vs-delegate
./run.sh --probe worktree                 # confirm isolation: only the variant's rules load
./run.sh A-v0.15.0 cc54515                # old rules: the main session delegates implementation
./run.sh B-single-loop worktree           # new rules
./compare.py results/A-v0.15.0.jsonl results/B-single-loop.jsonl
```

Each row records pass/fail, `total_cost_usd`, `duration_ms` and `num_turns`; `compare.py`
prints per-task pass counts and flags the tasks that flipped, marking a one-run difference as
noise. **It costs real API money** (`EVAL_RUNS` 3 × 10 tasks × 2 variants; a dry run of one
investigation task cost $0.07 on sonnet), so nothing here runs in CI — only the graders' shell is
syntax- and shellcheck-tested. Isolation relies on `--setting-sources project,local`,
`--strict-mcp-config` and `--plugin-dir`, probed on Claude Code 2.1.310; re-run `--probe` after
an upgrade.

## Why these rules

Each rule answers a failure that actually happened, not a preference:

- **Interview + plan gate** — mid-task corrections were already rare with it. Kept.
- **Churn-breaker (3rd edit of a file → failing test first)** — long rework loops on the main
  thread kept not converging. A failing test usually ends the loop; when it does not, a fresh
  opus debugger handed the failure output (not the theory) did — the one place a fresh context
  beats a warm one.
- **Subagent roles, hook-enforced** — spawns silently inherited the main loop's premium
  model and the cheap roles went unused. A default nobody sets is a default nobody notices. A
  rule keyed on read-vs-write sends a research task to the cheapest model and gets a shallow
  answer; keyed on role instead, reading-to-locate (Scout) and reading-to-report (Researcher)
  separate.
- **Bash guard** — `cd` into the current directory is always redundant, and a symbol grep in an
  indexed repo is the slower, less accurate way to ask a question the index already answers.
- **Foreground-wait guard** — waiting was the largest single sink of main-thread time, while the
  tool built for it went almost unused. A blocked foreground call cannot even be interrupted.
- **Process-wait guard** — an unbounded `while pgrep …; do sleep …; done` run in the background
  once hung for 1h30 and never notified anyone: `pgrep -f` matched the loop's own command line
  (a `[v]`-style escape only protects the pattern's own text, not a plain occurrence elsewhere on
  the same line), and a background loop that never exits never fires a completion notification.
- **In-flight block** — a recorded PASS proves a review ran, not that the test run it depended on
  had finished; a bounded poll loop prints its "finished" banner whether or not the process exited.
- **Commit gate** — a review ran, its findings were fixed, and the *fix* introduced a bug that
  reached the merge request with typecheck, lint, browser check and the full suite green, the specs
  having been written in the same pass under the same wrong assumption. A review only ever sees the
  code as it was when it ran; the gate closes the window after it.
- **Compact gate** — auto-compaction fires on the harness's clock, not on a task boundary, so it
  lands mid-edit and takes the working state that lived only in reasoning with it. Measured on
  Claude Code 2.1.263: an identical eight-file read task with the auto-compact window at 100k
  *failed* when compaction was allowed — "Autocompact is thrashing: the context refilled to the
  limit within 3 turns of the previous compact, 3 times in a row" — and *completed* when the gate
  blocked the same seven attempts. Blocking past the configured window is safe: that window is
  Claude Code's own accounting, not the model's hard ceiling, and a session measured at 159k
  tokens kept running normally against a configured window of 100k.
- **Why the gate enforces the ceiling instead of asking** — a `PreCompact` hook has no channel to
  the model. A blocking hook whose stderr instructed the model to emit a specific token produced
  no such token, and neither did one returning `hookSpecificOutput.additionalContext`. The block
  message is therefore written for the human watching the session; the model learns the checkpoint
  rule from injected context, and the release valve reads the real token count out of the
  transcript rather than trusting anyone to stop in time.
- **Subagent guard** — both rules it enforces were already written down as plain prose ("subagents
  never touch git state", "never write the checkpoint") and both were broken by a builder in the
  same session: one ran a translation-regenerating npm script followed by a destructive git
  checkout, discarding 18 uncommitted keys a sibling agent had just added; another overwrote the
  orchestrator's compaction checkpoint. A rule a subagent can silently violate under time pressure
  is not a rule. It fires only on subagent-originated calls — detected from the `agent_id` field
  Claude Code's hook payload carries exclusively for those — so it can never widen into a
  main-session-wide block.
- **Added-line rules** — a comment-style ban stated only in prose was violated about 80 times in
  one session (16 files) before someone had to run a dedicated cleanup pass to find and remove
  them all. Checking the rule mechanically, on exactly the lines a subagent added, catches it
  before the subagent hands control back — cheaper than a cleanup wave discovered later by a
  human or a reviewer.

## Tests

```bash
./tests/run.sh
```

Deterministic, no network, no API key. Validates every JSON manifest, checks that each hook
referenced by `hooks.json` exists and is executable, checks skill frontmatter, runs `bash -n`
and `shellcheck`, then exercises the hooks end-to-end against their real stdin/exit-code
contract — including a throwaway git repo for the commit gate (opt-in off, no marker, stale
marker, matching marker, docs-only, `--dry-run`).

`tests/check-context-budget.sh` additionally runs the injection hook for each document declared
in `hooks.json` and fails if a chunk would exceed the deliverable ceiling, if the `@@KIT@@`
placeholder survives expansion, if a `context/reference/` file is cited but missing (or ships but
is cited by nobody), or if the byte total stated in this README has gone stale.

## Uninstall

```bash
claude plugin uninstall workflow-kit@ncoevoet-workflow
```

Everything lives inside the plugin — uninstalling removes the injected context, every
hook, the commit gate, and the MCP declaration in one step.

## License

MIT
