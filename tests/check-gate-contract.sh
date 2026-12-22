#!/usr/bin/env bash
# check-gate-contract.sh — invariant gate over the prose contract.
#
# The plugin's product is instructions, so the failure mode is drift: the skill
# telling the model one marker path while the hook reads another, or the README
# advertising an opt-in step that no longer matches. Nothing in `bash -n` or the
# behavioural tests catches that — the hook and the skill are green in isolation
# and disagree with each other. These assertions pin the couplings.
#
# Exit 0 = consistent, 1 = drift found.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SKILL="$ROOT/skills/commit-gate-guard/SKILL.md"
HOOK="$ROOT/hooks/commit-gate-check.sh"
README="$ROOT/README.md"
STANDARDS="$ROOT/context/verification-standards.md"
ORCH="$ROOT/context/orchestration.md"
BASH_HOOK="$ROOT/hooks/bash-guard.sh"
rc=0

fail() { echo "  FAIL: $1" >&2; rc=1; }
ok()   { echo "  ok: $1"; }

# in <label> <needle> <file...>
in_files() {
    local label="$1" needle="$2"; shift 2
    local f
    for f in "$@"; do
        grep -qF -- "$needle" "$f" || { fail "$label — '$needle' missing from ${f#"$ROOT"/}"; return; }
    done
    ok "$label"
}

echo "check-gate-contract: skill <-> hook <-> README"

# 1. Both marker files are named identically wherever they are described or read.
in_files "last-pass marker documented"    ".claude/.commit-gate/last-pass"   "$SKILL"
in_files "last-review marker documented"  ".claude/.commit-gate/last-review" "$SKILL"
# The hook composes the path from the resolved gate dir, so assert the basename it reads.
in_files "hook reads the last-pass marker" "last-pass" "$HOOK"

# 2. The opt-in directory is the same string in all three places.
in_files "opt-in dir agrees" ".claude/.commit-gate" "$SKILL" "$HOOK" "$README"

# 2b. Writer and reader must anchor the gate directory on the SAME root. The skill writing the
#     marker cwd-relative while the hook walks up from the commit's run directory is the exact
#     drift that produced a nested second gate dir in a monorepo: `last-pass` over-blocked, and
#     a stale nested `last-review` would have shrunk the next delta review.
in_files "skill anchors the marker on the repo root" 'git rev-parse --show-toplevel' "$SKILL"
in_files "hook anchors the gate dir on the repo root" 'git rev-parse --show-toplevel' "$HOOK"
grep -q 'mkdir -p \.claude/\.commit-gate' "$SKILL" \
    && fail "skill still writes the gate dir cwd-relative — anchor it on \$(git rev-parse --show-toplevel)" \
    || ok "skill has no cwd-relative gate dir write"

# 3. The hook must stay opt-in — a regression here blocks commits in every repo
#    that merely installs the plugin.
grep -q 'exits 0 unless' "$SKILL" || fail "skill no longer documents the opt-in behaviour"
grep -qF 'commit-gate' "$HOOK" && grep -q 'gate_dir' "$HOOK" \
    || fail "hook no longer resolves an opt-in gate directory"
[ "$rc" -eq 0 ] && ok "opt-in contract documented and implemented"

# 4. The delta must be scoped to the last review, not the staged diff — that is the
#    whole point of the gate and the easiest thing to quietly narrow.
grep -q 'last-review' "$SKILL" && grep -qiE 'since the last (recorded )?review' "$SKILL" \
    && ok "delta is scoped to the last recorded review" \
    || fail "skill no longer scopes the delta to the last recorded review"

# 5. The review is bounded either way: `gate --fix` ends after two fix rounds, the fallback is one agent.
grep -qF 'at most two fix rounds' "$SKILL" && grep -qE 'Spawn \*\*ONE\*\*' "$SKILL" \
    && ok "both review paths are documented as bounded" \
    || fail "skill no longer bounds the review (two fix rounds, or one fallback agent)"

# 5b. What the commit relies on when review-all fixes findings: the scope is the delta, the verdict
#     read is this run's own, and the gate's edits end up in the commit it approves.
in_files "gate --fix reviews the delta" 'gate --fix since <baseline sha> --staged' "$SKILL"
in_files "gate --fix described to users" 'gate --fix' "$README"
grep -qF '`generated_at` is later than' "$SKILL" && grep -qF '`severityFloor` is `debt`' "$SKILL" \
    && ok "a stale or older verdict is not accepted" \
    || fail "skill no longer checks that the verdict belongs to this run"
in_files "gate edits are staged by path" '`git add` exactly those paths' "$SKILL"
in_files "a narrowed baseline reviews the staged diff" '`gate --fix --staged`' "$SKILL"
in_files "a blocked verdict fails the commit" '**`pass: false`** → FAIL' "$SKILL"
in_files "an incomplete review fails the commit" 'FAIL, and run it again' "$SKILL"
in_files "unstaged edits recorded before the gate" 'xargs -0 -r sha256sum > "$(git rev-parse --git-dir)/commit-gate-unstaged"' "$SKILL"
in_files "the index is recorded before the gate" 'git diff --cached | sha256sum > "$(git rev-parse --git-dir)/commit-gate-staged"' "$SKILL"
in_files "a file staged while the gate ran fails it" 'something was staged while the gate ran' "$SKILL"
in_files "the user's own unstaged edits are not staged" 'A path on a `<` line' "$SKILL"
in_files "edits the gate did not make are not staged" 'Any other path on a `>` line was edited by something else' "$SKILL"
in_files "the reviewed tree is the committed one" 'git diff --cached --name-only -z "$BASELINE"' "$SKILL"
in_files "that check runs again after staging" 'Then run the check of 1 again' "$SKILL"
in_files "markers are written after the gate's edits are staged" 'after the last `git add` of step 3a' "$SKILL"
# The three snippets that hash paths relative to the root start there, whatever the caller's directory.
[ "$(sed -n '/^#### 3a/,/^#### 3b/p' "$SKILL" | grep -cF 'cd "$(git rev-parse --show-toplevel)"')" -eq 3 ] \
    && ok "3a snippets run from the repository root" \
    || fail "a 3a snippet no longer starts with cd to the repository root"
in_files "fallback without review-all"   'single-pass fallback' "$SKILL"

# 6. Blocking severities are stated.
grep -qE 'CRITICAL' "$SKILL" && grep -qE 'IMPORTANT' "$SKILL" \
    && ok "blocking severities stated" \
    || fail "skill no longer states which severities block"

# 7. Every hook referenced by hooks.json exists, is executable, and is documented in the README.
# Extracted once so section 12 can check the reverse direction against the same list.
hooks_json_names=$(python3 - "$ROOT/hooks/hooks.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for entries in d.get("hooks", {}).values():
    for entry in entries:
        for hook in entry.get("hooks", []):
            cmd = hook.get("command", "")
            if "/hooks/" in cmd:
                print(cmd.split("/hooks/")[-1].strip('"').split()[0])
PY
)
while read -r name; do
    [ -n "$name" ] || continue
    [ -x "$ROOT/hooks/$name" ] || fail "hooks.json references hooks/$name which is missing or not executable"
    grep -qF "hooks/$name" "$README" || fail "hooks/$name is not documented in README.md"
done <<<"$hooks_json_names"
[ "$rc" -eq 0 ] && ok "hooks.json entries exist and are documented"

# 8. README version badge matches plugin.json.
ver=$(python3 -c "import json;print(json.load(open('$ROOT/.claude-plugin/plugin.json'))['version'])")
grep -qF "version-$ver-blue" "$README" \
    && ok "README badge matches plugin.json version ($ver)" \
    || fail "README version badge does not match plugin.json ($ver)"
mver=$(python3 -c "import json;print(json.load(open('$ROOT/.claude-plugin/marketplace.json'))['plugins'][0]['version'])")
[ "$mver" = "$ver" ] \
    && ok "marketplace.json matches plugin.json version ($ver)" \
    || fail "marketplace.json says $mver, plugin.json says $ver"

# 9. The in-flight block is the gate's second half — the marker proves a review ran, this
#    proves the run it depended on finished. Both PID sources and the dev/serve carve-out
#    must be described wherever they are read, or the block silently changes meaning.
in_files "inflight dir documented"       ".claude/.commit-gate/inflight" "$SKILL" "$README"
in_files "bg-watch convention documented" "run-tracked-" "$SKILL" "$README"
pid_glob=$(grep -F 'for pid_file in' "$HOOK")
[ -n "$pid_glob" ] && grep -qF '/inflight/*.pid' <<<"$pid_glob" && grep -qF 'run-tracked-*.pid' <<<"$pid_glob" \
    && ok "hook globs both pid sources" \
    || fail "hook no longer globs both inflight pid sources"
grep -qE 'dev\*\|serve\*' "$HOOK" && grep -qiE 'dev.*serve.*never block|beginning `dev` or `serve`' "$SKILL" \
    && ok "dev/serve carve-out implemented and documented" \
    || fail "dev/serve carve-out drifted between hook and skill"

# 10. The wait guard only helps if its block message names the alternative the standards
#     prescribe. A guard that says "no" without saying "instead" just gets worked around.
in_files "waiting rule documented"  "run_in_background" "$ORCH" "$README"
wait_msg=$(grep -F 'BLOCKED: foreground wait' "$BASH_HOOK")
[ -n "$wait_msg" ] && grep -qF 'run_in_background' <<<"$wait_msg" && grep -qF 'Monitor' <<<"$wait_msg" \
    && ok "wait guard names both alternatives in its message" \
    || fail "wait guard message no longer names run_in_background and Monitor"
grep -qF 'bash-guard.sh' "$ORCH" \
    && ok "standards credit the enforcing hook" \
    || fail "standards no longer name bash-guard.sh as the enforcer"

# 10b. The claim-class table and the tool-output rules are what verification-standards.md exists
#      to carry. Splitting the payload across documents is exactly the change that could leave
#      them behind while every other assertion in this file still passed.
in_files "claim-class table present"   "| **Tooling**" "$STANDARDS"
in_files "PIPESTATUS proof rule"       'PIPESTATUS[0]' "$STANDARDS"
in_files "tool-output rules present"   "Tool output — what you let into the context" "$STANDARDS"

echo
echo "11. spec gate <-> groundwork <-> README"
SPEC_HOOK="$ROOT/hooks/spec-gate-check.sh"
GROUNDWORK="$ROOT/context/groundwork.md"
COMMIT_HOOK="$ROOT/hooks/commit-gate-check.sh"

in_files "opt-in dir named everywhere"   '.claude/.spec-gate' "$SPEC_HOOK" "$README" "$GROUNDWORK"
in_files "spec path convention shared"   '.claude/specs/'     "$SPEC_HOOK" "$GROUNDWORK"
in_files "review heading shared"         '## Adversarial review' "$SPEC_HOOK" "$GROUNDWORK" "$README"

# The heading the hook actually matches, not just the literal in its message. If groundwork's
# skeleton and this awk pattern drift by one character every correct run is falsely blocked,
# and the behavioural tests stay green because they use their own fixtures.
grep -qF '[Aa]dversarial[[:space:]]+[Rr]eview' "$SPEC_HOOK" \
    && ok "hook matcher pattern present (not just the prose literal)" \
    || fail "spec-gate matcher pattern changed — re-pin it against groundwork's skeleton"

# Both gates must agree on what counts as code.
excl='(\.md$|^\.claude/|/\.claude/)'
if grep -qF -- "$excl" "$SPEC_HOOK" && grep -qF -- "$excl" "$COMMIT_HOOK"; then
    ok "both gates share the code/docs exclusion literal"
else
    fail "the two gates no longer share the exclusion literal"
fi

grep -qF 'exits 0 unless' "$SPEC_HOOK" \
    && ok "spec gate documents its opt-in" \
    || fail "spec-gate-check.sh no longer documents the opt-in"

# Every env var the hook reads must be documented, or users cannot find the escape.
for v in WORKFLOW_SPEC_GATE WORKFLOW_SPEC_GATE_FREE_FILES WORKFLOW_SPEC_GATE_WINDOW_MIN WORKFLOW_SPEC_GATE_TTL_MIN; do
    grep -qF "$v" "$README" || fail "env var $v is read by the hook but undocumented in README"
done
grep -qF 'WORKFLOW_SPEC_GATE=off' "$SPEC_HOOK" \
    && ok "block message names the kill switch" \
    || fail "spec-gate block message no longer names WORKFLOW_SPEC_GATE"

echo
echo "12. every hooks/*.sh file is wired into hooks.json"
# The reverse of section 7: that direction checks hooks.json -> filesystem (every
# reference resolves); this checks filesystem -> hooks.json (nothing ships unwired).
# Reuses the same $hooks_json_names extraction, not a second parser.
for f in "$ROOT"/hooks/*.sh; do
    [ -e "$f" ] || continue
    base=$(basename "$f")
    grep -qxF "$base" <<<"$hooks_json_names" \
        || fail "hooks/$base exists on disk but is not referenced by hooks.json"
done
[ "$rc" -eq 0 ] && ok "every hooks/*.sh file is wired into hooks.json"

echo
echo "13. agent-model-pin.sh <-> verification-standards.md <-> README"
PIN_HOOK="$ROOT/hooks/agent-model-pin.sh"

for role in Scout Researcher Builder Refuter Debugger; do
    in_files "role '$role' documented" "$role" "$PIN_HOOK" "$ORCH"
done
in_files "fable named in the hook, README and standards" "fable" "$PIN_HOOK" "$README" "$ORCH"

grep -qF 'read-only mechanical' "$README" \
    && fail "retired 'read-only mechanical' wording still present in README.md" \
    || ok "retired 'read-only mechanical' wording is gone from README.md"

exit "$rc"
