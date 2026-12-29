#!/usr/bin/env bash
# Behavioural tests for the PreToolUse hooks.
# Contract under test: hook reads a PreToolUse JSON payload on stdin and exits
#   0 = allow, 2 = block (message on stderr).
#
# Note: the grep fixtures below are built by concatenation rather than written as
# literals, because bash-guard.sh blocks a symbol-grep in an indexed repo — and this
# repository is itself indexed, so a literal fixture would block the test author.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
HOOKS="$(cd "$HERE/.." && pwd)/hooks"
pass=0; fail=0

# check <name> <expected-exit> <hook> <json>
check() {
    local name="$1" want="$2" hook="$3" json="$4" got err
    err=$(printf '%s' "$json" | "$HOOKS/$hook" 2>&1 >/dev/null)
    got=$?
    if [ "$got" = "$want" ]; then
        pass=$((pass + 1)); echo "  ok: $name"
    else
        fail=$((fail + 1)); echo "  FAIL: $name (want exit $want, got $got) ${err:0:400}"
    fi
}

# check_stderr <name> <expected-exit> <hook> <json> <substring> — as check, but also asserts
# the hook's stderr contains <substring>, so a block message's actual text is pinned, not just
# its exit code.
check_stderr() {
    local name="$1" want="$2" hook="$3" json="$4" needle="$5" got err
    err=$(printf '%s' "$json" | "$HOOKS/$hook" 2>&1 >/dev/null)
    got=$?
    if [ "$got" != "$want" ]; then
        fail=$((fail + 1)); echo "  FAIL: $name (want exit $want, got $got)"
    elif ! grep -qF -- "$needle" <<<"$err"; then
        fail=$((fail + 1)); echo "  FAIL: $name (stderr missing '$needle')"
    else
        pass=$((pass + 1)); echo "  ok: $name"
    fi
}

# check_env <name> <expected-exit> <hook> <json> <VAR=VAL>... — as check, but with the
# named variables set for the hook process only, so a kill switch or a tuning knob can be
# exercised without leaking into the rest of the run.
check_env() {
    local name="$1" want="$2" hook="$3" json="$4" got
    shift 4
    printf '%s' "$json" | env "$@" "$HOOKS/$hook" >/dev/null 2>&1
    got=$?
    if [ "$got" = "$want" ]; then
        pass=$((pass + 1)); echo "  ok: $name"
    else
        fail=$((fail + 1)); echo "  FAIL: $name (want exit $want, got $got)"
    fi
}

# check_no_jq <name> <expected-exit> <hook> <json> — as check, but runs the hook under a
# minimal PATH (a mktemp -d dir holding launchers of bash and cat only; a link to bash.exe does not start), so `command -v jq`
# genuinely fails and the fail-open guard is exercised for real. Stripping PATH entirely (or
# shadowing jq with an exported shell function) both measured wrong: an empty PATH also
# removes cat, and `command -v` resolves a shadowed shell function, so the guard never fires.
check_no_jq() {
    local name="$1" want="$2" hook="$3" json="$4" got tmpbin tool
    tmpbin=$(mktemp -d)
    for tool in bash cat; do
        printf '#!%s\nexec "%s" "$@"\n' "$(command -v bash)" "$(command -v "$tool")" > "$tmpbin/$tool"
        chmod +x "$tmpbin/$tool"
    done
    printf '%s' "$json" | env PATH="$tmpbin" "$HOOKS/$hook" >/dev/null 2>&1
    got=$?
    rm -rf "$tmpbin"
    if [ "$got" = "$want" ]; then
        pass=$((pass + 1)); echo "  ok: $name"
    else
        fail=$((fail + 1)); echo "  FAIL: $name (want exit $want, got $got)"
    fi
}

# drive <path>, backslash <path>: the two spellings Windows has for an existing path, C:/dir and C:\dir.
# Elsewhere a stand-in for Git Bash's cygpath makes every drive the root folder, so both name the same path.
if ! command -v cygpath >/dev/null 2>&1; then
    stand_in=$(mktemp -d)
    trap 'rm -rf "$stand_in"' EXIT
    cat > "$stand_in/cygpath" <<'SH'
#!/usr/bin/env bash
case "$1" in
    -m) printf 'D:%s\n' "$2" ;;
    -u) p=${2//\\//}; printf '%s\n' "${p#[A-Za-z]:}" ;;
esac
SH
    chmod +x "$stand_in/cygpath"
    PATH="$stand_in:$PATH"
fi
drive() { cygpath -m "$1"; }
backslash() { local p; p=$(drive "$1"); printf '%s' "${p//\//\\}"; }

echo "== lib/paths.sh =="
# same_path <name> <expected> <actual>
same_path() {
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1)); echo "  ok: $1"
    else
        fail=$((fail + 1)); echo "  FAIL: $1 (want '$2', got '$3')"
    fi
}
# shellcheck source=../hooks/lib/paths.sh
. "$HOOKS/lib/paths.sh"
same_path "drive path converted"              "$HOOKS" "$(posix_path "$(drive "$HOOKS")")"
same_path "backslash path converted"          "$HOOKS" "$(posix_path "$(backslash "$HOOKS")")"
same_path "network path converted"            "//nas/photos" "$(posix_path '\\nas\photos')"
same_path "posix path unchanged"              "/a b/c" "$(posix_path '/a b/c')"
same_path "relative path unchanged"           "a:b/c" "$(posix_path 'a:b/c')"
same_path "no cygpath -> unchanged"           'C:/a' "$(PATH='' posix_path 'C:/a')"
for pair in '/a/b /a' '/a /' '/ /' '//nas/photos //nas' '//nas /' 'a/b a' 'a .'; do
    same_path "parent of ${pair% *}" "${pair#* }" "$(parent_dir "${pair% *}")"
done
same_path "cygpath fails -> empty"            "" "$(cygpath() { return 1; }; posix_path 'C:/a')"

# A walk to the parent folders ends for every spelling; `timeout` answers 124 when it does not.
# The server of the network path exists: Windows looks for an unknown one for about 10 s per file test.
# One payload for all hooks: each field is what one of them asks for before its walk starts.
nowhere=$(mktemp -d)
walk() { # walk <hook file> <cwd>
    local tool=Bash
    case "$1" in *spec-gate-check.sh) tool=Edit ;; esac
    jq -cn --arg tool "$tool" --arg cwd "$2" --arg f "$2/a.ts" '{tool_name:$tool,tool_input:{file_path:$f,command:"git commit -m x; grep -rn someSymbol src"},cwd:$cwd,agent_id:"",session_id:"s",trigger:"auto",source:"startup"}' \
        | if [[ "$1" == *subagent-guard.sh ]]; then jq -c '.agent_id = "a" | .tool_input.command = "ls"'; else cat; fi \
        | timeout 20 bash "$1" 2>&1
}
hooks_with_paths="added-line-rules-check bash-guard commit-gate-check compact-gate-check compact-resume spec-gate-check subagent-guard"
for hook in $hooks_with_paths; do
    for from in "$(backslash "$nowhere")" 'Q:\none\such' '\\localhost\none\such' 'none/such'; do
        walk "$HOOKS/$hook.sh" "$from" >/dev/null; got=$?
        same_path "$hook ends from $from" "" "$([ "$got" = 124 ] && echo endless)"
    done
done

# At the top folder "$d/name" is //name, a network path on Windows, found there now and then though it does not exist.
walked=$(grep -ohE '(\[ -[def] |=)"\$\{?[ad](%/)?\}?/\.(claude|codegraph)' "$HOOKS"/*.sh)
same_path "every folder walk names //name nowhere" "" "$(grep -v '%/}/' <<<"$walked")"
same_path "every folder walk uses parent_dir" 9 "$(cat "$HOOKS"/*.sh | grep -cE '^ *[ad]=\$\(parent_dir "\$[ad]"\)$')"
same_path "folder walks found" 12 "$(grep -c '%/}/' <<<"$walked")"

# The shared file is found from the hook's own folder and through a link; a hook copied without it says so and ends.
alone=$(mktemp -d)
for hook in $hooks_with_paths; do
    same_path "$hook started from its folder" "" "$(cd "$HOOKS" && walk "$hook.sh" "$nowhere")"
    if ln -s "$HOOKS/$hook.sh" "$alone/link.sh" 2>/dev/null && [ -L "$alone/link.sh" ]; then
        same_path "$hook started through a link" "" "$(walk "$alone/link.sh" "$nowhere")"
    fi
    rm -f "$alone/link.sh"
    cp "$HOOKS/$hook.sh" "$alone/"
    out=$(walk "$alone/$hook.sh" "$nowhere"); got=$?
    same_path "$hook copied alone ends with 1" 1 "$got"
    grep -qF lib/paths.sh <<<"$out"; same_path "$hook copied alone names the missing file" 0 $?
done
rm -rf "$nowhere" "$alone"

echo "== agent-model-pin.sh =="
check "spawn without model is blocked"        2 agent-model-pin.sh '{"tool_input":{"subagent_type":"general-purpose"}}'
check "spawn with model is allowed"           0 agent-model-pin.sh '{"tool_input":{"subagent_type":"general-purpose","model":"opus"}}'
check "fork is exempt"                        0 agent-model-pin.sh '{"tool_input":{"subagent_type":"fork"}}'
check "fork without model still exempt"       0 agent-model-pin.sh '{"tool_input":{"subagent_type":"fork","model":""}}'
check "model haiku is allowed"                0 agent-model-pin.sh '{"tool_input":{"model":"haiku"}}'
check "model sonnet is allowed"               0 agent-model-pin.sh '{"tool_input":{"model":"sonnet"}}'
check "model fable is blocked"                2 agent-model-pin.sh '{"tool_input":{"model":"fable"}}'
check "model banana is blocked"               2 agent-model-pin.sh '{"tool_input":{"model":"banana"}}'
check "fork exempt even with model fable"     0 agent-model-pin.sh '{"tool_input":{"subagent_type":"fork","model":"fable"}}'
check_stderr "no-model message says no explicit model" 2 agent-model-pin.sh \
    '{"tool_input":{"subagent_type":"general-purpose"}}' \
    "BLOCKED: subagent spawn without an explicit model."
check_stderr "invalid-model message echoes the offending value" 2 agent-model-pin.sh \
    '{"tool_input":{"model":"banana"}}' \
    "'banana' is not a valid subagent model"
check_stderr "fable message names the orchestrator" 2 agent-model-pin.sh \
    '{"tool_input":{"model":"fable"}}' \
    "fable is the orchestrator's model"
check_no_jq "valid payload allowed without jq" 0 agent-model-pin.sh '{"tool_input":{"model":"haiku"}}'
# Non-blocking nudge toward the typed agents: exit 0, PreToolUse additionalContext on stdout.
# check_stdout <name> <hook> <json> <substring-or-empty> — exit must be 0; an empty needle
# asserts stdout is empty.
check_stdout() {
    local name="$1" hook="$2" json="$3" needle="$4" got out
    out=$(printf '%s' "$json" | "$HOOKS/$hook" 2>/dev/null)
    got=$?
    if [ "$got" != 0 ]; then
        fail=$((fail + 1)); echo "  FAIL: $name (want exit 0, got $got)"
    elif [ -z "$needle" ] && [ -n "$out" ]; then
        fail=$((fail + 1)); echo "  FAIL: $name (expected no stdout, got '$out')"
    elif [ -n "$needle" ] && ! jq -e --arg n "$needle" '.hookSpecificOutput.hookEventName == "PreToolUse" and (.hookSpecificOutput.additionalContext | contains($n))' <<<"$out" >/dev/null 2>&1; then
        fail=$((fail + 1)); echo "  FAIL: $name (stdout lacks additionalContext '$needle': '$out')"
    else
        pass=$((pass + 1)); echo "  ok: $name"
    fi
}
check_stdout "general-purpose spawn nudged, not blocked" agent-model-pin.sh \
    '{"tool_input":{"subagent_type":"general-purpose","model":"sonnet"}}' "workflow-kit:builder"
check_stdout "untyped spawn nudged, not blocked"         agent-model-pin.sh \
    '{"tool_input":{"model":"opus"}}' "workflow-kit:scout"
check_stdout "nudge names refuter and cannot-nest"       agent-model-pin.sh \
    '{"tool_input":{"model":"haiku"}}' "cannot nest"
check_stdout "typed builder spawn gets no nudge"         agent-model-pin.sh \
    '{"tool_input":{"subagent_type":"workflow-kit:builder","model":"sonnet"}}' ""
check_stdout "other plugin's typed agent gets no nudge"  agent-model-pin.sh \
    '{"tool_input":{"subagent_type":"Explore","model":"haiku"}}' ""
check "general-purpose without model still blocked" 2 agent-model-pin.sh '{"tool_input":{"subagent_type":"general-purpose"}}'

echo
echo "== bash-guard.sh =="
tmp_plain=$(mktemp -d); tmp_cg=$(mktemp -d); mkdir -p "$tmp_cg/.codegraph"
G="grep"
symbol_grep="$G -rn 'MySym""bol' ."
literal_grep="$G -rn 'two words' ."
check "cd into cwd is blocked"                2 bash-guard.sh "{\"tool_input\":{\"command\":\"cd $tmp_plain && ls\"},\"cwd\":\"$tmp_plain\"}"
check "cd into cwd, drive path, is blocked"   2 bash-guard.sh "{\"tool_input\":{\"command\":\"cd $(drive "$tmp_plain") && ls\"},\"cwd\":\"$tmp_plain\"}"
check "cd elsewhere is allowed"               0 bash-guard.sh "{\"tool_input\":{\"command\":\"cd /tmp && ls\"},\"cwd\":\"$tmp_plain\"}"
check "plain command is allowed"              0 bash-guard.sh "{\"tool_input\":{\"command\":\"ls -la\"},\"cwd\":\"$tmp_plain\"}"
check "symbol grep blocked when indexed"      2 bash-guard.sh "{\"tool_input\":{\"command\":\"$symbol_grep\"},\"cwd\":\"$tmp_cg\"}"
check "symbol grep allowed when not indexed"  0 bash-guard.sh "{\"tool_input\":{\"command\":\"$symbol_grep\"},\"cwd\":\"$tmp_plain\"}"
check "literal multi-word grep allowed"       0 bash-guard.sh "{\"tool_input\":{\"command\":\"$literal_grep\"},\"cwd\":\"$tmp_cg\"}"

# Recursive grep: per-path index resolution, docs/config exemptions, regex patterns allowed.
# bg <name> <exit> <command> <cwd> — command is JSON-encoded by jq, so quotes need no escaping.
guard() { check "$1" "$2" bash-guard.sh "$(jq -nc --arg c "$3" --arg d "$4" '{tool_input:{command:$c},cwd:$d}')"; }
guard_err() { check_stderr "$1" "$2" bash-guard.sh "$(jq -nc --arg c "$3" --arg d "$4" '{tool_input:{command:$c},cwd:$d}')" "$5"; }
S="time""out"
guard "unquoted symbol grep over src blocked when indexed"   2 "$G -rn $S src"                       "$tmp_cg"
guard "symbol grep over a path outside any index allowed"   0 "$G -rn $S $tmp_plain"                "$tmp_cg"
guard "symbol grep over ~/.claude/skills path allowed"     0 "$G -rn $S ~/.claude/skills/ship"     "$tmp_cg"
guard "symbol grep over a .claude dir allowed"             0 "$G -rn $S apps/ng/.claude/patterns"  "$tmp_cg"
guard "symbol grep over *.md glob allowed"                 0 "$G -rn $S docs/*.md"                 "$tmp_cg"
guard "symbol grep over json/yml/yaml files allowed"       0 "$G -rn $S a.json b.yml c.yaml"       "$tmp_cg"
guard "symbol grep over md + src still blocked"            2 "$G -rn $S README.md src"             "$tmp_cg"
guard "symbol grep from unindexed cwd into indexed dir blocked" 2 "$G -rn $S $tmp_cg/src"          "$tmp_plain"
guard "regex pattern with parens allowed"                  0 "$G -rn 'type(scope)' src"            "$tmp_cg"
guard "regex pattern with alternation allowed"             0 "$G -rn 'foo|bar' src"                "$tmp_cg"
guard "regex pattern with backslash allowed"               0 "$G -rn 'foo\\.bar' src"              "$tmp_cg"
guard "symbol given with -e blocked"                       2 "$G -rn -e $S src"                    "$tmp_cg"
guard "chained symbol grep blocked"                        2 "ls && $G -rn $S src"                 "$tmp_cg"
guard "non-recursive symbol grep allowed"                  0 "$G -n $S src/a.ts"                   "$tmp_cg"
guard_err "symbol grep message names codegraph_explore"    2 "$G -rn $S src" "$tmp_cg" "codegraph_explore"
err=$(printf '%s' "$(jq -nc --arg c "$G -rn $S src" --arg d "$tmp_cg" '{tool_input:{command:$c},cwd:$d}')" | "$HOOKS/bash-guard.sh" 2>&1 >/dev/null)
if grep -qE 'codegraph_(search|callers|node)' <<<"$err"; then
    fail=$((fail + 1)); echo "  FAIL: symbol grep message still names a removed codegraph tool"
else
    pass=$((pass + 1)); echo "  ok: symbol grep message names no removed codegraph tool"
fi

# Main-session git safety: force push and blanket staging blocked; normal push/add allowed.
P="git pu""sh"; A="git a""dd"
guard "push -f blocked"                         2 "$P -f origin main"                    "$tmp_plain"
guard "push --force blocked"                    2 "$P --force"                           "$tmp_plain"
guard "push --force-with-lease blocked"         2 "$P --force-with-lease origin br"      "$tmp_plain"
guard "push --force-with-lease=ref blocked"     2 "$P --force-with-lease=br origin br"   "$tmp_plain"
guard "push +refspec blocked"                   2 "$P origin +br"                        "$tmp_plain"
guard "push -fu cluster blocked"                2 "$P -fu origin br"                     "$tmp_plain"
guard "push -uf cluster blocked"                2 "$P -uf origin br"                     "$tmp_plain"
guard "push -C dir --force blocked"             2 "git -C /tmp/x pu""sh --force"         "$tmp_plain"
guard "chained && push -f blocked"              2 "git status && $P -f"                  "$tmp_plain"
guard "chained ; push --force blocked"          2 "git fetch; $P --force"                "$tmp_plain"
guard "plain push allowed"                      0 "$P"                                   "$tmp_plain"
guard "push -u origin br allowed"               0 "$P -u origin br"                      "$tmp_plain"
guard "push -o value containing f allowed"      0 "$P -o ci.skip-foo origin br"          "$tmp_plain"
guard "add -A blocked"                          2 "$A -A"                                "$tmp_plain"
guard "add --all blocked"                       2 "$A --all"                             "$tmp_plain"
guard "add . blocked"                           2 "$A ."                                 "$tmp_plain"
guard "add -C dir . blocked"                    2 "git -C /tmp/x a""dd ."                "$tmp_plain"
guard "chained add -A && commit blocked"        2 "$A -A && git commit -m x"             "$tmp_plain"
guard "add path/file allowed"                   0 "$A path/file.ts"                      "$tmp_plain"
guard "add ./src/x.ts allowed"                  0 "$A ./src/x.ts"                        "$tmp_plain"
guard "add -p path allowed"                     0 "$A -p src/x.ts"                       "$tmp_plain"
guard "quoted force-push text allowed"          0 "echo '$P --force'"                    "$tmp_plain"
guard "force-push text in a commit message allowed" 0 "git commit -m 'never $P -f'"      "$tmp_plain"
guard "push --mirror blocked"                2 "$P --mirror origin"                   "$tmp_plain"
guard "heredoc body with push -f allowed"    0 "cat > f <<EOF
$P -f
EOF"                                                                                   "$tmp_plain"
guard "quoted heredoc body with add . allowed" 0 "cat <<'EOF'
$A .
EOF"                                                                                   "$tmp_plain"
guard "<<- heredoc with tab-indented delimiter allowed" 0 "cat <<-EOF
	$P --force
	EOF"                                                                                  "$tmp_plain"
guard "push -f after a heredoc still blocked" 2 "cat > f <<EOF
$P -f
EOF
$P -f"                                                                                 "$tmp_plain"
guard "here-string is not a heredoc"         2 "cat <<< x; $P -f"                     "$tmp_plain"
check "subagent call skips git safety"       0 bash-guard.sh "$(jq -nc --arg c "$P --force" --arg d "$tmp_plain" '{tool_input:{command:$c},cwd:$d,agent_id:"ag-1"}')"
guard_err "force-push message offers the ! escape" 2 "$P --force" "$tmp_plain" "! git push --force"
guard_err "blanket-add message says stage explicit paths" 2 "$A -A" "$tmp_plain" "stage explicit paths"

# Foreground waiting: a poll loop or a >=10s delay on the main thread is blocked; the same
# work with run_in_background is not, and short settling delays outside a loop stay allowed.
poll_loop='until ss -ltn | grep -q 4210; do sleep 3; done'
check "foreground poll loop blocked"          2 bash-guard.sh "{\"tool_input\":{\"command\":\"$poll_loop\"},\"cwd\":\"$tmp_plain\"}"
check "same poll loop in background allowed"  0 bash-guard.sh "{\"tool_input\":{\"command\":\"$poll_loop\",\"run_in_background\":true},\"cwd\":\"$tmp_plain\"}"
check "long bare delay blocked"               2 bash-guard.sh "{\"tool_input\":{\"command\":\"sleep 240; gh pr checks 3\"},\"cwd\":\"$tmp_plain\"}"
check "bounded for-loop poll blocked"         2 bash-guard.sh "{\"tool_input\":{\"command\":\"for i in 1 2 3; do pgrep pytest || break; sleep 10; done\"},\"cwd\":\"$tmp_plain\"}"
check "short settling delay allowed"          0 bash-guard.sh "{\"tool_input\":{\"command\":\"kill -9 123; sleep 1; pgrep -f stub\"},\"cwd\":\"$tmp_plain\"}"
check "quoted sleep literal allowed"          0 bash-guard.sh "{\"tool_input\":{\"command\":\"grep -n 'sleep 30' notes.txt\"},\"cwd\":\"$tmp_plain\"}"
check "heredoc writing a wait loop allowed"   0 bash-guard.sh "{\"tool_input\":{\"command\":\"cat > w.sh <<EOF\\nsleep 30\\nEOF\"},\"cwd\":\"$tmp_plain\"}"

# Process-wait loops: unbounded while/until on pgrep/pidof/ps|grep is blocked in BOTH
# foreground and background; bounded (timeout-wrapped, or a counted for-loop) is allowed;
# a pgrep -f pattern that self-matches the loop's own command line is blocked even bounded.
pgrep_loop='while pgrep -f mysvc >/dev/null; do sleep 5; done; echo done'
check "unbounded pgrep wait loop blocked (fg)"      2 bash-guard.sh "{\"tool_input\":{\"command\":\"$pgrep_loop\"},\"cwd\":\"$tmp_plain\"}"
check "unbounded pgrep wait loop blocked (bg)"      2 bash-guard.sh "{\"tool_input\":{\"command\":\"$pgrep_loop\",\"run_in_background\":true},\"cwd\":\"$tmp_plain\"}"
pidof_loop='until pidof mysvc >/dev/null; do sleep 5; done'
check "unbounded pidof wait loop blocked"           2 bash-guard.sh "{\"tool_input\":{\"command\":\"$pidof_loop\"},\"cwd\":\"$tmp_plain\"}"
psgrep_loop='while ps aux | grep -q mysvc; do sleep 5; done'
check "unbounded ps|grep wait loop blocked"         2 bash-guard.sh "{\"tool_input\":{\"command\":\"$psgrep_loop\"},\"cwd\":\"$tmp_plain\"}"
bounded_for='for i in $(seq 1 120); do pgrep mysvc >/dev/null || break; sleep 5; done'
check "bounded for-loop pgrep wait allowed"         0 bash-guard.sh "{\"tool_input\":{\"command\":\"$bounded_for\"},\"cwd\":\"$tmp_plain\"}"
bounded_timeout="timeout 600 bash -c 'while pgrep mysvc >/dev/null; do sleep 5; done'"
check "timeout-wrapped pgrep wait loop allowed"     0 bash-guard.sh "{\"tool_input\":{\"command\":\"$bounded_timeout\"},\"cwd\":\"$tmp_plain\"}"
incident="while pgrep -f 'node.*[v]itest' >/dev/null; do sleep 5; done; npx vitest run tests"
check "incident command (self-matching pgrep -f) blocked" 2 bash-guard.sh "{\"tool_input\":{\"command\":\"$incident\"},\"cwd\":\"$tmp_plain\"}"
check "plain background vitest run allowed"         0 bash-guard.sh "{\"tool_input\":{\"command\":\"npx vitest run tests\",\"run_in_background\":true},\"cwd\":\"$tmp_plain\"}"
rm -rf "$tmp_plain" "$tmp_cg"

echo
echo "== commit-gate-check.sh =="
# Point the bg-watch PID lookup at a scratch dir so a real run on this machine cannot
# leak into the assertions below.
RUN_TRACKED_DIR=$(mktemp -d); export RUN_TRACKED_DIR
# Throwaway git repo with one staged code file.
repo=$(mktemp -d)
(
    cd "$repo" || exit 1
    git init -q .
    git config user.email t@t.t; git config user.name t
    echo "initial" > README.md; git add README.md; git commit -qm init
    mkdir -p src; echo "const a = 1;" > src/a.ts; git add src/a.ts
) >/dev/null 2>&1
J="{\"tool_input\":{\"command\":\"git commit -m x\"},\"cwd\":\"$repo\"}"

check "non-commit command ignored"            0 commit-gate-check.sh "{\"tool_input\":{\"command\":\"git status\"},\"cwd\":\"$repo\"}"
check "gate not enabled -> allowed"           0 commit-gate-check.sh "$J"

mkdir -p "$repo/.claude/.commit-gate"
check "enabled, no marker -> blocked"         2 commit-gate-check.sh "$J"

# The words "git commit" in data are not a commit; every spelling of a real one still is.
gate_cmd() { jq -n --arg c "$1" --arg d "$repo" '{tool_input:{command:$c},cwd:$d}'; }
says=$'[{"impact":"A plain git commit would record it","evidence":"git log -p (the last commit)"}]'
check "git commit in heredoc data ignored"    0 commit-gate-check.sh "$(gate_cmd $'python3 put.py --slot a <<\'JSON\'\n'"$says"$'\nJSON')"
check "same with <<- and a second heredoc"    0 commit-gate-check.sh "$(gate_cmd $'cat <<-A > a; cat <<B > b\n\tgit commit\n\tA\ngit commit\nB\nls')"
check "another git verb, then the word commit" 0 commit-gate-check.sh "$(gate_cmd $'git diff HEAD > d\necho "--- commit abc"; git show abc')"
check "commit after a heredoc -> blocked"     2 commit-gate-check.sh "$(gate_cmd $'cat > n <<\'E\'\ntext\nE\ngit commit -F n')"
check "commit reading a heredoc -> blocked"   2 commit-gate-check.sh "$(gate_cmd $'git commit -F - <<\'E\'\nmsg --dry-run\nE')"
check "heredoc fed to a shell -> blocked"     2 commit-gate-check.sh "$(gate_cmd $'bash <<\'E\'\ngit commit -m x\nE')"
check "heredoc run by python -> blocked"      2 commit-gate-check.sh "$(gate_cmd $'python3 - <<\'E\'\nimport os; os.system("git commit -m x")\nE')"
check "script written, then run -> blocked"   2 commit-gate-check.sh "$(gate_cmd $'cat > x.sh <<\'E\'\ngit commit -m x\nE\n./x.sh')"
check "unterminated heredoc -> blocked"       2 commit-gate-check.sh "$(gate_cmd $'echo $((1<<3))\ngit commit -m x')"
check "git -C with a substitution -> blocked" 2 commit-gate-check.sh "$(gate_cmd 'git -C $(git rev-parse --show-toplevel) commit -m x')"
check "git -c with quoted value -> blocked"   2 commit-gate-check.sh "$(gate_cmd 'git -c user.name="A; B" --no-pager commit -m x')"
check "options in a variable -> blocked"      2 commit-gate-check.sh "$(gate_cmd 'git $OPTS commit -m x')"
check "quoted options variable -> blocked"     2 commit-gate-check.sh "$(gate_cmd 'git "$OPTS" commit -m x')"
check "quoted options array -> blocked"        2 commit-gate-check.sh "$(gate_cmd 'git "${ARGS[@]}" commit -m x')"
check "quoted -C -> blocked"                   2 commit-gate-check.sh "$(gate_cmd "git \"-C\" $repo commit -m x")"
check "quoted option with escaped quotes -> blocked" 2 commit-gate-check.sh "$(gate_cmd 'git "-cuser.name=\"A B\"" commit -m x')"
check "options from a command -> blocked"  2 commit-gate-check.sh "$(gate_cmd 'git $(cat opts) commit -m x')"
check "options from a default -> blocked"  2 commit-gate-check.sh "$(gate_cmd 'git ${OPTS:-a b} commit -m x')"
check "a quoted path after git -> allowed" 0 commit-gate-check.sh "$(gate_cmd 'grep git "docs/" commit.md')"
check "--attr-source with a value -> blocked"  2 commit-gate-check.sh "$(gate_cmd 'git --attr-source HEAD commit -m x')"
check "heredoc fed to \$SHELL -> blocked"      2 commit-gate-check.sh "$(gate_cmd $'"$SHELL" <<\'E\'\ngit commit -m x\nE')"
check "heredoc read by python -> blocked"      2 commit-gate-check.sh "$(gate_cmd $'python3 <<\'E\'\nimport os; os.system("git commit -m x")\nE')"
check "continued line -> blocked"             2 commit-gate-check.sh "$(gate_cmd $'git \\\n  commit -m x')"
check "--dry-run ignored"                     0 commit-gate-check.sh "{\"tool_input\":{\"command\":\"git commit --dry-run\"},\"cwd\":\"$repo\"}"

( cd "$repo" && git diff --cached | sha256sum | cut -d' ' -f1 > .claude/.commit-gate/last-pass )
check "marker matches staged diff -> allowed" 0 commit-gate-check.sh "$J"

# In-flight verification blocks the commit even with a matching marker.
mkdir -p "$repo/.claude/.commit-gate/inflight"
sleep 300 & live=$!
echo "$live" > "$repo/.claude/.commit-gate/inflight/test.pid"
check "live gate run -> blocked"              2 commit-gate-check.sh "$J"

mv "$repo/.claude/.commit-gate/inflight/test.pid" "$repo/.claude/.commit-gate/inflight/dev-server.pid"
check "dev/serve kind never blocks"           0 commit-gate-check.sh "$J"

echo "$live" > "$RUN_TRACKED_DIR/run-tracked-build.pid"
check "bg-watch pid file honoured"            2 commit-gate-check.sh "$J"
rm -f "$RUN_TRACKED_DIR/run-tracked-build.pid"

kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
dead=$(bash -c 'echo $$')
echo "$dead" > "$repo/.claude/.commit-gate/inflight/test.pid"
rm -f "$repo/.claude/.commit-gate/inflight/dev-server.pid"
check "stale pid file does not block"         0 commit-gate-check.sh "$J"
rm -rf "$repo/.claude/.commit-gate/inflight"

( cd "$repo" && echo "const b = 2;" >> src/a.ts && git add src/a.ts )
check "stale marker -> blocked"               2 commit-gate-check.sh "$J"

# Monorepo: the gate directory is anchored on the repository ROOT, so a nested one left in a
# sub-project cannot shadow it. Both halves of the gate must resolve the same directory —
# the skill writes the marker at the root and the hook has to read it there no matter which
# directory the commit runs from. Before this was anchored, a commit run from the sub-project
# read the nested marker: `last-pass` over-blocked, and a nested `last-review` would have
# silently shrunk the next delta review.
mono=$(mktemp -d)
(
    cd "$mono" || exit 1
    git init -q .
    git config user.email t@t.t; git config user.name t
    echo initial > README.md; git add README.md; git commit -qm init
    mkdir -p apps/ng/src; echo "const a = 1;" > apps/ng/src/a.ts; git add apps/ng/src/a.ts
    mkdir -p .claude/.commit-gate apps/ng/.claude/.commit-gate
    git diff --cached | sha256sum | cut -d' ' -f1 > .claude/.commit-gate/last-pass
    echo "0000000000000000000000000000000000000000000000000000000000000000" \
        > apps/ng/.claude/.commit-gate/last-pass
) >/dev/null 2>&1
check "root marker wins from the repo root" 0 commit-gate-check.sh \
    "{\"tool_input\":{\"command\":\"git commit -m x\"},\"cwd\":\"$mono\"}"
check "root marker wins from a sub-project" 0 commit-gate-check.sh \
    "{\"tool_input\":{\"command\":\"git commit -m x\"},\"cwd\":\"$mono/apps/ng\"}"
# And the root marker still has to be right — the anchoring must not turn into "always allow".
echo bad > "$mono/.claude/.commit-gate/last-pass"
check "wrong root marker still blocks from a sub-project" 2 commit-gate-check.sh \
    "{\"tool_input\":{\"command\":\"git commit -m x\"},\"cwd\":\"$mono/apps/ng\"}"

# Docs-only staged diff is never gated, even with a stale marker present.
repo2=$(mktemp -d)
(
    cd "$repo2" || exit 1
    git init -q .
    git config user.email t@t.t; git config user.name t
    echo x > README.md; git add README.md; git commit -qm init
    mkdir -p .claude/.commit-gate
    echo "## docs" >> README.md; git add README.md
) >/dev/null 2>&1
check "docs-only staged -> allowed"           0 commit-gate-check.sh "{\"tool_input\":{\"command\":\"git commit -m d\"},\"cwd\":\"$repo2\"}"

# --- the gate follows the repo the commit RUNS in, not the session cwd ----------------
# `cd /other-repo && git commit` commits somewhere else entirely. Resolving from cwd alone
# blocks repos that never opted in, and — worse — silently skips the gate when the commit
# lands in an opt-in repo from a session sitting elsewhere.
# Fixtures: $repo is opt-in with a stale marker (-> blocked), $plain never opted in (-> allowed),
# so the exit code alone says which repository the hook resolved.
plain=$(mktemp -d)
(
    cd "$plain" || exit 1
    git init -q .
    git config user.email t@t.t; git config user.name t
    echo x > README.md; git add README.md; git commit -qm init
    mkdir -p src; echo "const c = 3;" > src/c.ts; git add src/c.ts
) >/dev/null 2>&1

cg() { # cg <payload-cwd> <command> -> PreToolUse payload
    printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$2" "$1"
}

check "cd to a non-gated repo -> allowed"     0 commit-gate-check.sh "$(cg "$repo"  "cd $plain && git commit -m x")"
check "cd to the gated repo -> blocked"       2 commit-gate-check.sh "$(cg "$plain" "cd $repo && git commit -m x")"
check "semicolon separator honoured"          0 commit-gate-check.sh "$(cg "$repo"  "cd $plain; git commit -m x")"
check "single-quoted cd path honoured"        0 commit-gate-check.sh "$(cg "$repo"  "cd '$plain' && git commit -m x")"
check "double-quoted cd path honoured"        2 commit-gate-check.sh "$(cg "$plain" "cd \\\"$repo\\\" && git commit -m x")"
check "subshell cd honoured"                  0 commit-gate-check.sh "$(cg "$repo"  "(cd $plain && git commit -m x)")"
check "last cd before the commit wins"        2 commit-gate-check.sh "$(cg "$plain" "cd $plain && cd $repo && git commit -m x")"
check "cd after the commit is ignored"        2 commit-gate-check.sh "$(cg "$repo"  "git commit -m x && cd $plain")"
check "cd inside a message is not a cd"       0 commit-gate-check.sh "$(cg "$plain" "git commit -m 'cd $repo now'")"
check "no cd -> payload cwd (gated)"          2 commit-gate-check.sh "$(cg "$repo"  "git commit -m x")"
check "no cd -> payload cwd (non-gated)"      0 commit-gate-check.sh "$(cg "$plain" "git commit -m x")"

# Fail safe: anything we cannot resolve without a shell falls back to the payload cwd.
check "missing cd target -> cwd (gated)"      2 commit-gate-check.sh "$(cg "$repo"  "cd $repo/nope && git commit -m x")"
check "missing cd target -> cwd (non-gated)"  0 commit-gate-check.sh "$(cg "$plain" "cd $plain/nope && git commit -m x")"
check "unexpanded variable -> cwd"            2 commit-gate-check.sh "$(cg "$repo"  "cd \$TARGET && git commit -m x")"

# Windows spellings of the same folders, in the command and in the payload's cwd.
json_backslash() { local p; p=$(backslash "$1"); printf '%s' "${p//\\/\\\\}"; } # cg escapes nothing
check "cd to a drive path honoured"           2 commit-gate-check.sh "$(cg "$plain" "cd $(drive "$repo") && git commit -m x")"
check "git -C with a drive path honoured"     2 commit-gate-check.sh "$(cg "$plain" "git -C $(drive "$repo") commit -m x")"
check "quoted backslash path honoured"        2 commit-gate-check.sh "$(cg "$plain" "cd '$(json_backslash "$repo")' && git commit -m x")"
check "missing drive path -> cwd (non-gated)" 0 commit-gate-check.sh "$(cg "$plain" "cd $(drive "$repo")/nope && git commit -m x")"
check "backslash cwd is gated"                2 commit-gate-check.sh "$(cg "$(json_backslash "$repo")" "git commit -m x")"
check "backslash cwd, non-gated"              0 commit-gate-check.sh "$(cg "$(json_backslash "$plain")" "git commit -m x")"

# ~ is expanded, against a throwaway HOME so the real one is never touched.
thome=$(mktemp -d)
(
    mkdir -p "$thome/gated" && cd "$thome/gated" || exit 1
    git init -q .
    git config user.email t@t.t; git config user.name t
    echo x > README.md; git add README.md; git commit -qm init
    mkdir -p .claude/.commit-gate src; echo "const d = 4;" > src/d.ts; git add src/d.ts
) >/dev/null 2>&1
HOME=$thome check "tilde cd path expanded"    2 commit-gate-check.sh "$(cg "$plain" "cd ~/gated && git commit -m x")"

# The target is parsed, never executed: a command substitution must not run.
sentinel="$plain/EXECUTED"
check "command substitution -> cwd"           2 commit-gate-check.sh "$(cg "$repo" "cd \$(touch $sentinel; echo $plain) && git commit -m x")"
if [ -e "$sentinel" ]; then
    fail=$((fail + 1)); echo "  FAIL: the cd target was executed to resolve it"
else
    pass=$((pass + 1)); echo "  ok: the cd target is never executed"
fi

# `git -C <path> … commit` relocates the commit exactly like a cd, so it is the same
# false-pass hole. git applies each -C in turn, left to right, relative to the previous —
# and only before the subcommand: `git commit -C <ref>` is --reuse-message, not a path.
check "git -C to a non-gated repo -> allowed" 0 commit-gate-check.sh "$(cg "$repo"  "git -C $plain commit -m x")"
check "git -C to the gated repo -> blocked"   2 commit-gate-check.sh "$(cg "$plain" "git -C $repo commit -m x")"
check "quoted -C path honoured"               2 commit-gate-check.sh "$(cg "$plain" "git -C \\\"$repo\\\" commit -m x")"
check "quoted -C option honoured"            2 commit-gate-check.sh "$(cg "$plain" "git \\\"-C\\\" $repo commit -m x")"
check "single-quoted -C option honoured"     2 commit-gate-check.sh "$(cg "$plain" "git '-C' $repo commit -m x")"
check "-C is relative to the cd in effect"    2 commit-gate-check.sh "$(cg "$plain" "cd $thome && git -C gated commit -m x")"
check "-C options are cumulative"             2 commit-gate-check.sh "$(cg "$plain" "git -C $thome -C gated commit -m x")"
check "missing -C target keeps the dir"       2 commit-gate-check.sh "$(cg "$plain" "cd $repo && git -C nope commit -m x")"
check "unresolvable -C keeps the dir"         2 commit-gate-check.sh "$(cg "$plain" "cd $repo && git -C \$T commit -m x")"
check "-C after the subcommand is a ref"      2 commit-gate-check.sh "$(cg "$repo"  "git commit -C $plain -m x")"
check "-C inside a message is not a flag"     0 commit-gate-check.sh "$(cg "$plain" "git commit -m 'reuse -C $repo here'")"

rm -rf "$repo" "$repo2" "$plain" "$thome" "$RUN_TRACKED_DIR"

echo
echo "== spec-gate-check.sh =="
# Opt-in root 7 levels above the edited file, to prove the walk is uncapped (the commit
# gate stops at 6 because it starts from cwd; this one starts from a source file).
sg=$(mktemp -d)
deep="$sg/a/b/c/d/e/f/g"; mkdir -p "$deep"
SPEC_DIR="$sg/.claude/specs"

ed() { # ed <abs-file> -> Edit payload
    printf '{"tool_input":{"file_path":"%s"},"cwd":"%s"}' "$1" "$sg"
}

# Not enabled anywhere: never blocks, whatever the file count.
check "no opt-in dir -> allowed"              0 spec-gate-check.sh "$(ed "$deep/a.ts")"

mkdir -p "$sg/.claude/.spec-gate"
export WORKFLOW_SPEC_GATE_FREE_FILES=0

# Enabled, no spec at all.
check "opt-in, no spec -> blocked"            2 spec-gate-check.sh "$(ed "$deep/a.ts")"
check "docs are never gated"                  0 spec-gate-check.sh "$(ed "$sg/README.md")"
check ".claude/ files never gated"            0 spec-gate-check.sh "$(ed "$sg/.claude/settings.json")"

# Writing the spec must never be blocked, including when it creates the directory,
# and including with FREE_FILES=0 (self-lockout regression).
check "spec write allowed (creates dir)"      0 spec-gate-check.sh "$(ed "$SPEC_DIR/x.md")"
mkdir -p "$SPEC_DIR"

# A spec with no adversarial-review section does not satisfy the gate.
printf '# Spec: x\n\n## Steps\n1. do it\n' > "$SPEC_DIR/x.md"
printf '%s\n' "$SPEC_DIR/x.md" > "$sg/.claude/.spec-gate/current"
check "spec without review section -> blocked" 2 spec-gate-check.sh "$(ed "$deep/a.ts")"

# Findings-style section passes. Uses BLOCKER via concatenation so this file does not
# itself look like a findings list to any future scanner.
SEV="BLOCK""ER"
{ printf '# Spec: x\n\n## Adversarial review\n\n'; printf -- '- %s: something is wrong\n' "$SEV"; printf -- '- GAP: something is missing\n- NOTE: minor\n'; } > "$SPEC_DIR/x.md"
check "review section with findings -> allowed" 0 spec-gate-check.sh "$(ed "$deep/a.ts")"

# "none found" needs six enumerated checks; two is not enough.
{ printf '# Spec: x\n\n## Adversarial review\n\nVerified, none found.\n\n'; printf -- '- requirements\n- files\n'; } > "$SPEC_DIR/x.md"
check "none-found with 2 checks -> blocked"   2 spec-gate-check.sh "$(ed "$deep/a.ts")"
{ printf '# Spec: x\n\n## Adversarial review\n\nVerified, none found.\n\n'; printf -- '- requirements\n- files\n- verify checks\n- edge paths\n- premises\n- contracts\n'; } > "$SPEC_DIR/x.md"
check "none-found with 6 checks -> allowed"   0 spec-gate-check.sh "$(ed "$deep/a.ts")"

# A markdown table is this repo's house style for structured lists and must count.
{ printf '# Spec: x\n\n## Adversarial review\n\nVerified, none found.\n\n'; printf '| # | check |\n|---|---|\n'; for i in 1 2 3 4 5 6; do printf '| %s | c%s |\n' "$i" "$i"; done; } > "$SPEC_DIR/x.md"
check "none-found as 6-row table -> allowed"  0 spec-gate-check.sh "$(ed "$deep/a.ts")"

# Pointer hygiene: expired, or naming a spec outside the resolved root, does not unlock.
{ printf '# Spec: x\n\n## Adversarial review\n\n'; printf -- '- %s: x\n' "$SEV"; } > "$SPEC_DIR/x.md"
touch -d '-2 days' "$sg/.claude/.spec-gate/current"
check "expired pointer -> blocked"            2 spec-gate-check.sh "$(ed "$deep/a.ts")"
printf '%s\n' "$SPEC_DIR/x.md" > "$sg/.claude/.spec-gate/current"
other=$(mktemp -d); mkdir -p "$other/.claude/specs"
cp "$SPEC_DIR/x.md" "$other/.claude/specs/x.md"
printf '%s\n' "$other/.claude/specs/x.md" > "$sg/.claude/.spec-gate/current"
check "pointer outside root -> blocked"       2 spec-gate-check.sh "$(ed "$deep/a.ts")"
printf '%s\n' "$SPEC_DIR/x.md" > "$sg/.claude/.spec-gate/current"

# Free-file budget: first N distinct files pass without any spec.
rm -f "$sg/.claude/.spec-gate/current" "$sg/.claude/.spec-gate/touched"
WORKFLOW_SPEC_GATE_FREE_FILES=2 check "1st file free"  0 spec-gate-check.sh "$(ed "$deep/f1.ts")"
WORKFLOW_SPEC_GATE_FREE_FILES=2 check "2nd file free"  0 spec-gate-check.sh "$(ed "$deep/f2.ts")"
WORKFLOW_SPEC_GATE_FREE_FILES=2 check "3rd file gated" 2 spec-gate-check.sh "$(ed "$deep/f3.ts")"

# Kill switch.
WORKFLOW_SPEC_GATE=off check "kill switch -> allowed" 0 spec-gate-check.sh "$(ed "$deep/a.ts")"

# Write creating a not-yet-existing directory must still resolve (readlink -m, not -f).
check "write into missing dir -> blocked"     2 spec-gate-check.sh "$(ed "$deep/brand/new/dir/n.ts")"

# Bash: a command that writes files is gated per written file, exactly like an Edit — so a
# scripted bulk edit cannot route around the spec. The spec above is still unreviewed and
# FREE_FILES is 0 here, so every detected write blocks.
bs() { # bs <command> [cwd] -> Bash payload
    jq -cn --arg c "$1" --arg cwd "${2:-$sg}" '{tool_name:"Bash",tool_input:{command:$c},cwd:$cwd}'
}
touch "$deep/t.ts"
check "bash: sed -i on source -> blocked"       2 spec-gate-check.sh "$(bs "sed -i 's/a/b/' $deep/t.ts")"
check "bash: sed without -i -> allowed"         0 spec-gate-check.sh "$(bs "sed -n 1p $deep/t.ts")"
touch "$deep/list-item.ts"
check "bash: '-i' inside a file name -> allowed" 0 spec-gate-check.sh "$(bs "sed -n 1p $deep/list-item.ts")"
check "bash: network path in code is not looked up" 0 spec-gate-check.sh "$(bs "python3 -c \"re.write(r'\\\\${deep//\//\\}\\t.ts')\"")"
check "bash: sed -i.bak -> blocked"             2 spec-gate-check.sh "$(bs "sed -i.bak 's/a/b/' $deep/t.ts")"
check "bash: perl -pi -> blocked"               2 spec-gate-check.sh "$(bs "perl -pi -e 's/a/b/' $deep/t.ts")"
check "bash: redirect to new file -> blocked"   2 spec-gate-check.sh "$(bs "echo x > $deep/new.ts")"
# Without cygpath \\name and C:\name are ordinary file names, gated like any other.
if [ -n "${stand_in:-}" ]; then
    PATH="${PATH#"$stand_in:"}" check "bash: redirect to \\\\name without cygpath -> blocked" 2 spec-gate-check.sh "$(bs 'echo x > \\\\new.ts')"
    PATH="${PATH#"$stand_in:"}" check "bash: redirect to C:\\name without cygpath -> blocked" 2 spec-gate-check.sh "$(bs 'echo x > C:\\new.ts')"
fi
check "bash: 2>&1 and /tmp redirect -> allowed" 0 spec-gate-check.sh "$(bs "ls $deep 2>&1 > /tmp/wk-sg-test.log")"
check "bash: tee -a -> blocked"                 2 spec-gate-check.sh "$(bs "echo x | tee -a $deep/t.ts")"
check "bash: redirect to .md -> allowed"        0 spec-gate-check.sh "$(bs "echo x > $sg/NOTES.md")"
check "bash: python heredoc write -> blocked"   2 spec-gate-check.sh "$(bs "python3 - <<'EOF'
from pathlib import Path
Path('$deep/t.ts').write_text('x')
EOF")"
check "bash: python read-only -> allowed"       0 spec-gate-check.sh "$(bs "python3 -c 'print(open(\"$deep/t.ts\").read())'")"
# Dotted names (os.path, p.write) are not files; a heredoc '>' is a comparison, not a redirect.
check "bash: dotted names not files -> allowed" 0 spec-gate-check.sh "$(bs "python3 - <<'EOF'
import os.path
if 2 > 1: open('/tmp/wk-sg-test.txt', 'w').write(os.path.sep)
EOF")"
mkdir -p "$sg/tools"
printf "from pathlib import Path\nPath('%s').write_text('x')\n" "$deep/t.ts" > "$sg/tools/fix.py"
check "bash: script file by path -> blocked"    2 spec-gate-check.sh "$(bs "python3 tools/fix.py")"
check "bash: node -e writeFileSync -> blocked"  2 spec-gate-check.sh "$(bs "node -e \"require('fs').writeFileSync('$deep/t.ts', 'x')\"")"
check "bash: read-only command -> allowed"      0 spec-gate-check.sh "$(bs "cat $deep/t.ts | wc -l")"
check_stderr "bash: block names the file"       2 spec-gate-check.sh "$(bs "sed -i 's/a/b/' $deep/t.ts")" "Bash write blocked — this command writes $deep/t.ts"
WORKFLOW_SPEC_GATE=off check "bash: kill switch -> allowed" 0 spec-gate-check.sh "$(bs "sed -i 's/a/b/' $deep/t.ts")"
# Edit and Bash writes spend ONE free-file budget: mixing tools must not double the allowance.
rm -f "$sg/.claude/.spec-gate/touched"
touch "$deep/f2.ts"
WORKFLOW_SPEC_GATE_FREE_FILES=2 check "budget: edit 1st file free"   0 spec-gate-check.sh "$(ed "$deep/f1.ts")"
WORKFLOW_SPEC_GATE_FREE_FILES=2 check "budget: bash 2nd file free"   0 spec-gate-check.sh "$(bs "sed -i 's/a/b/' $deep/f2.ts")"
WORKFLOW_SPEC_GATE_FREE_FILES=2 check "budget: edit 3rd file gated"  2 spec-gate-check.sh "$(ed "$deep/f3.ts")"
# A reviewed spec opens the gate for Bash writes too.
cp "$SPEC_DIR/x.md" "$sg/x.md.bak"
{ printf '# Spec: x\n\n## Adversarial review\n\n'; printf -- '- %s: x\n- GAP: y\n- NOTE: z\n' "$SEV"; } > "$SPEC_DIR/x.md"
printf '%s\n' "$SPEC_DIR/x.md" > "$sg/.claude/.spec-gate/current"
check "bash: reviewed spec -> allowed"          0 spec-gate-check.sh "$(bs "sed -i 's/a/b/' $deep/t.ts")"
mv "$sg/x.md.bak" "$SPEC_DIR/x.md"
rm -rf "$sg/tools" "$sg/.claude/.spec-gate/current" "$sg/.claude/.spec-gate/touched" /tmp/wk-sg-test.log /tmp/wk-sg-test.txt

# ExitPlanMode is gated from the plan text (tool_input.plan), never from prior edits: in plan
# mode nothing has been edited yet. Fixtures use generic paths only.
rm -rf "$SPEC_DIR" "$sg/.claude/.spec-gate/touched" "$sg/.claude/.spec-gate/current"
mkdir -p "$SPEC_DIR"
pm() { # pm <plan text> [cwd] [extra tool_input json members] -> real-shaped ExitPlanMode payload
    jq -cn --arg plan "$1" --arg cwd "${2:-$sg}" '{tool_name:"ExitPlanMode",tool_input:{plan:$plan,planFilePath:"/nonexistent/plan.md"},cwd:$cwd}'
}
good="$SPEC_DIR/good.md"; bad="$SPEC_DIR/bad.md"
{ printf '# Spec: x\n\n## Adversarial review\n\n'; printf -- '- %s: x\n- GAP: y\n- NOTE: z\n' "$SEV"; } > "$good"
printf '# Spec: x\n\n## Steps\n1. do it\n' > "$bad"
unset WORKFLOW_SPEC_GATE_FREE_FILES
check "plan, no spec, no waiver -> blocked"        2 spec-gate-check.sh "$(pm 'Just do the thing.')"
check "plan, waiver -> allowed"                    0 spec-gate-check.sh "$(pm $'Intro\nSpec: none — one-line typo fix')"
check "plan, bold/bullet waiver -> allowed"        0 spec-gate-check.sh "$(pm $'- **Spec:** none — trivial')"
check "plan, absolute reviewed spec -> allowed"    0 spec-gate-check.sh "$(pm "Spec: \`$good\`")"
check "plan, drive path of a reviewed spec -> allowed"   0 spec-gate-check.sh "$(pm "Spec: \`$(drive "$good")\`")"
check "plan, backslash path of a reviewed spec -> allowed" 0 spec-gate-check.sh "$(pm "Spec: \`$(backslash "$good")\`")"
doubled=$(drive "$good"); doubled="${doubled/:\//://}"
check "plan, drive path with a doubled slash -> allowed" 0 spec-gate-check.sh "$(pm "Spec: \`$doubled\`")"
check "plan, web address with a missing spec -> blocked" 2 spec-gate-check.sh "$(pm "Spec: $good, from https://nohost.invalid/.claude/specs/gone.md")"
check "plan, letter and colon glued to a relative spec -> allowed" 0 spec-gate-check.sh "$(pm 'Spec:s:.claude/specs/good.md')"
check "plan, backslash path of an unreviewed spec -> blocked" 2 spec-gate-check.sh "$(pm "See $(backslash "$bad") for details")"
check "plan, unreviewed spec -> blocked"           2 spec-gate-check.sh "$(pm "See $bad for details")"
check "plan, missing spec path in opt-in -> blocked" 2 spec-gate-check.sh "$(pm "See $SPEC_DIR/nope.md")"
check "plan, one valid + one unreviewed -> blocked" 2 spec-gate-check.sh "$(pm "$good and $bad")"
check "plan, toplevel-relative spec from subdir -> allowed" 0 spec-gate-check.sh "$(pm 'Spec: .claude/specs/good.md' "$deep")"
check "plan, glob mention only -> blocked"         2 spec-gate-check.sh "$(pm 'Specs live in `.claude/specs/*.md`.')"
check "plan, empty plan and no file -> blocked"    2 spec-gate-check.sh "$(pm '')"
# planFilePath fallback when tool_input.plan is absent.
pf=$(mktemp); printf 'Spec: %s\n' "$good" > "$pf"
check "plan via planFilePath, reviewed spec -> allowed" 0 spec-gate-check.sh "$(jq -cn --arg pf "$pf" --arg cwd "$sg" '{tool_name:"ExitPlanMode",tool_input:{planFilePath:$pf},cwd:$cwd}')"
rm -f "$pf"
# Inline spec: the main thread wrote spec + review into its own plan file (no file named).
inline_ok=$'# Plan\n\n## Steps\n1. x\n\n## Adversarial review\n\n- BLOCKER: a\n- GAP: b\n- NOTE: c\n'
check "plan, inline reviewed spec -> allowed"      0 spec-gate-check.sh "$(pm "$inline_ok")"
check "plan, inline thin review -> blocked"        2 spec-gate-check.sh "$(pm $'# Plan\n\n## Adversarial review\n\nlooks fine\n')"
# A change that needs no adversary says so, with a reason, on a line of its own.
no_adv='Adversarial review: not needed — local fix, no contract or shared state'
check "plan, no adversary needed -> allowed"        0 spec-gate-check.sh "$(pm $'# Plan\n\n## Steps\n1. x\n\n'"$no_adv")"
check "plan, no adversary, bold bullet -> allowed"  0 spec-gate-check.sh "$(pm '- **Adversarial review:** not needed - layout only, one template')"
check "plan, no adversary, no reason -> blocked"    2 spec-gate-check.sh "$(pm 'Adversarial review: not needed')"
check "plan, no adversary, template reason -> blocked" 2 spec-gate-check.sh "$(pm 'Adversarial review: not needed — <reason>')"
check "plan, no adversary, long placeholder -> blocked" 2 spec-gate-check.sh "$(pm 'Adversarial review: not needed — <why this change touches none of them>')"
check "plan, no adversary, dashes only -> blocked"  2 spec-gate-check.sh "$(pm 'Adversarial review: not needed — ------------------')"
check "plan, no adversary, quoted in a fence -> blocked" 2 spec-gate-check.sh "$(pm $'# Plan\n\n```markdown\n'"$no_adv"$'\n```\n')"
check "plan, no adversary, short reason -> allowed" 0 spec-gate-check.sh "$(pm 'Adversarial review: not needed — CSS only')"
check "plan, no adversary, all bold -> allowed"     0 spec-gate-check.sh "$(pm '1. **Adversarial review: not needed** — docs only')"
check "plan, no adversary, mid-sentence -> blocked" 2 spec-gate-check.sh "$(pm "The gate accepts $no_adv")"
printf '# Spec: x\n\n## Steps\n1. do it\n\n%s\n' "$no_adv" > "$SPEC_DIR/noadv.md"
rm -f "$sg/.claude/.spec-gate/current" # else the pointer of an earlier test opens the edit below
check "plan, spec that needs no adversary -> allowed" 0 spec-gate-check.sh "$(pm "Spec: $SPEC_DIR/noadv.md")"
WORKFLOW_SPEC_GATE_FREE_FILES=0 check "edit under that spec -> allowed" 0 spec-gate-check.sh "$(ed "$deep/noadv.ts")"
rm -f "$SPEC_DIR/noadv.md" "$sg/.claude/.spec-gate/current"
# The canonical home plan file becomes the Edit-path pointer; a non-home plans file never does.
fake_home=$(mktemp -d); mkdir -p "$fake_home/.claude/plans"
hp="$fake_home/.claude/plans/main-plan.md"; printf '%s' "$inline_ok" > "$hp"
rm -f "$sg/.claude/.spec-gate/current"
HOME="$fake_home" check "plan, inline via home planFilePath -> allowed" 0 spec-gate-check.sh "$(jq -cn --arg pf "$hp" --arg cwd "$sg" '{tool_name:"ExitPlanMode",tool_input:{planFilePath:$pf},cwd:$cwd}')"
[ "$(cat "$sg/.claude/.spec-gate/current" 2>/dev/null)" = "$hp" ] && { echo "  ok: home plan file recorded as pointer"; pass=$((pass + 1)); } || { echo "  FAIL: home plan file not recorded as pointer"; fail=$((fail + 1)); }
stash_specs=$(mktemp -d); mv "$SPEC_DIR"/*.md "$stash_specs"/ 2>/dev/null  # no fallback spec: only the pointer can open the gate
HOME="$fake_home" WORKFLOW_SPEC_GATE_FREE_FILES=0 check "edit after inline approval -> allowed" 0 spec-gate-check.sh "$(ed "$deep/after.ts")"
mv "$stash_specs"/*.md "$SPEC_DIR"/ 2>/dev/null; rmdir "$stash_specs"
other=$(mktemp -d); mkdir -p "$other/.claude/plans"; op="$other/.claude/plans/x.md"; printf '%s' "$inline_ok" > "$op"
rm -f "$sg/.claude/.spec-gate/current"
HOME="$fake_home" check "plan, inline via non-home plans file -> allowed, no pointer" 0 spec-gate-check.sh "$(jq -cn --arg pf "$op" --arg cwd "$sg" '{tool_name:"ExitPlanMode",tool_input:{planFilePath:$pf},cwd:$cwd}')"
[ -f "$sg/.claude/.spec-gate/current" ] && { echo "  FAIL: non-home plans file recorded as pointer"; fail=$((fail + 1)); } || { echo "  ok: non-home plans file not recorded"; pass=$((pass + 1)); }
# Groundwork says: write inline, copy to .claude/specs/ after approval — naming that target must not block.
check "plan, inline + names not-yet-copied spec target -> allowed" 0 spec-gate-check.sh "$(pm "$inline_ok"$'\nAfter approval copy this spec to .claude/specs/later.md\n')"
check "plan, inline + names existing unreviewed spec -> blocked" 2 spec-gate-check.sh "$(pm "$inline_ok"$'\nSee '"$bad")"
# The pointer is the file the Edit path re-reads: never record an unreviewed planFilePath.
unrev="$fake_home/.claude/plans/unreviewed.md"; printf '# Plan\n\nno review here\n' > "$unrev"
printf '%s\n' "$hp" > "$sg/.claude/.spec-gate/current"
HOME="$fake_home" check "inline text ok, unreviewed planFilePath -> allowed" 0 spec-gate-check.sh "$(jq -cn --arg plan "$inline_ok" --arg pf "$unrev" --arg cwd "$sg" '{tool_name:"ExitPlanMode",tool_input:{plan:$plan,planFilePath:$pf},cwd:$cwd}')"
[ "$(cat "$sg/.claude/.spec-gate/current")" = "$hp" ] && { echo "  ok: unreviewed planFilePath not recorded, prior pointer kept"; pass=$((pass + 1)); } || { echo "  FAIL: unreviewed planFilePath overwrote the pointer"; fail=$((fail + 1)); }
rm -f "$sg/.claude/.spec-gate/current"
rm -rf "$fake_home" "$other"
# Opt-in is decided first: no opt-in anywhere -> a bogus path is not our business.
plain=$(mktemp -d)
check "plan, cwd not opted in, no spec -> allowed" 0 spec-gate-check.sh "$(pm 'no spec here' "$plain")"
check "plan, cwd not opted in, spec owner opted in -> validated" 2 spec-gate-check.sh "$(pm "See $bad" "$plain")"
rm -rf "$plain"
# Markdown links and glued paths must still yield the path (`[ ] , : =` end a path).
check "plan, markdown link -> allowed"             0 spec-gate-check.sh "$(pm 'Spec: [.claude/specs/good.md](.claude/specs/good.md)')"
check "plan, Spec:/abs glued -> allowed"           0 spec-gate-check.sh "$(pm "Spec:$good")"
check "plan, comma-glued relative -> allowed"      0 spec-gate-check.sh "$(pm 'x,.claude/specs/good.md')"
# Waiver precedence: a named spec is always validated; the waiver only covers "names none".
check "plan, waiver + unreviewed spec -> blocked"  2 spec-gate-check.sh "$(pm "Spec: none — trust me. Also see $bad")"
check "plan, waiver alone -> allowed"              0 spec-gate-check.sh "$(pm 'Spec: none — typo')"
# A stale spec must not reopen the gate (the pointer would be rewritten fresh).
stale="$SPEC_DIR/stale.md"; cp "$good" "$stale"; touch -d '1 day ago' "$stale"
check "plan, spec older than TTL -> blocked"       2 spec-gate-check.sh "$(pm "Spec: $stale")"
# A spec from a repo that never opted in approves nothing in an opted-in cwd.
check "plan, foreign non-opted-in spec -> blocked" 2 spec-gate-check.sh "$(pm "Spec: $other/.claude/specs/x.md")"
# Plan-mode agent files count only under the canonical $HOME/.claude/plans/.
mkdir -p "$other/.claude/plans"; cp "$good" "$other/.claude/plans/q-agent-1.md"
check "plan, foreign agent plan file -> not a spec" 2 spec-gate-check.sh "$(pm "Spec: $other/.claude/plans/q-agent-1.md")"
# A plan-mode agent file under $HOME is accepted as the spec, and its pointer unlocks edits.
# Every fresh spec in the fallback dir is aged out first, so only the pointer can open the gate.
fh=$(mktemp -d); mkdir -p "$fh/.claude/plans"
cp "$good" "$fh/.claude/plans/x-agent-a1b2.md"
rm -f "$sg/.claude/.spec-gate/current"
HOME="$fh" check "plan naming agent plan file -> allowed" 0 spec-gate-check.sh "$(pm "Spec: $fh/.claude/plans/x-agent-a1b2.md")"
touch -d '1 day ago' "$SPEC_DIR"/*.md
export WORKFLOW_SPEC_GATE_FREE_FILES=0
HOME="$fh" check "agent-file pointer opens the Edit gate (no fresh fallback spec)" 0 spec-gate-check.sh "$(ed "$deep/a.ts")"
# Symlinked $HOME: the pointer and the named path are compared canonically.
fl=$(mktemp -u); ln -s "$fh" "$fl"
rm -f "$sg/.claude/.spec-gate/current"
HOME="$fl" check "symlinked HOME, tilde path -> allowed" 0 spec-gate-check.sh "$(pm 'Spec: ~/.claude/plans/x-agent-a1b2.md')"
HOME="$fl" check "symlinked HOME, pointer opens Edit gate" 0 spec-gate-check.sh "$(ed "$deep/a.ts")"
rm -f "$fl"; rm -rf "$fh"
unset WORKFLOW_SPEC_GATE_FREE_FILES
touch "$SPEC_DIR"/*.md
# Nested opt-in roots: a plan from sub/ naming a parent-level spec opens BOTH levels. The spec is
# aged out after approval so neither edit can pass through the fallback scan — only the pointers.
mkdir -p "$sg/sub/.claude/.spec-gate" "$sg/sub/x"
rm -f "$sg/.claude/.spec-gate/current"
check "nested: plan from sub naming parent spec"   0 spec-gate-check.sh "$(pm "Spec: $good" "$sg/sub")"
touch -d '1 day ago' "$SPEC_DIR"/*.md
export WORKFLOW_SPEC_GATE_FREE_FILES=0
check "nested: edit in sub allowed (pointer only)" 0 spec-gate-check.sh "$(printf '{"tool_input":{"file_path":"%s"},"cwd":"%s"}' "$sg/sub/x/a.ts" "$sg/sub")"
check "nested: edit in parent allowed (pointer only)" 0 spec-gate-check.sh "$(ed "$deep/a.ts")"
rm -rf "$sg/sub"
unset WORKFLOW_SPEC_GATE_FREE_FILES
rm -rf "$sg" "$other"

echo
echo "== compact-gate-check.sh =="
# PreCompact contract: exit 0 = the compaction proceeds, 2 = it is deferred with the reason
# on stderr. Same opt-in shape as the other gates, keyed on .claude/.compact-gate/.
cgt=$(mktemp -d)
CGATE="$cgt/.claude/.compact-gate"

pc() { # pc <trigger> <session-id> -> PreCompact payload
    printf '{"session_id":"%s","trigger":"%s","cwd":"%s"}' "$2" "$1" "$cgt"
}

check "manual compaction is never gated"      0 compact-gate-check.sh "$(pc manual s1)"
check "auto, no opt-in dir -> allowed"        0 compact-gate-check.sh "$(pc auto s1)"

mkdir -p "$CGATE"
check "opt-in, no checkpoint -> blocked"      2 compact-gate-check.sh "$(pc auto s1)"

# Freshness is mtime(checkpoint) > consumed_at, so the fixture is stamped explicitly into the
# future: writing it and re-running the hook can otherwise land in the same clock second, which
# ties rather than wins.
mkdir -p "$CGATE/sessions"
printf 'phase: implement\nnext: run the tests\n' > "$CGATE/sessions/s1.md"
touch -d '+1 hour' "$CGATE/sessions/s1.md"
check "fresh checkpoint -> allowed"           0 compact-gate-check.sh "$(pc auto s1)"
check "same checkpoint again -> blocked"      2 compact-gate-check.sh "$(pc auto s1)"
touch -d '+2 hours' "$CGATE/sessions/s1.md"
check "rewritten checkpoint -> allowed"       0 compact-gate-check.sh "$(pc auto s1)"

# Consuming a checkpoint must not remove it — compact-resume.sh replays the same file after
# the gate has passed on it.
if [ -f "$CGATE/sessions/s1.md" ]; then
    pass=$((pass + 1)); echo "  ok: the consumed checkpoint is left on disk"
else
    fail=$((fail + 1)); echo "  FAIL: the gate deleted the checkpoint it consumed"
fi

check_env "kill switch -> allowed"            0 compact-gate-check.sh "$(pc auto s2)" WORKFLOW_COMPACT_GATE=off

# The session id is interpolated into a path, so a traversing one must be rejected before any
# mkdir or stat runs — not merely fail to match an existing file.
before=$(find "$cgt" | sort)
check "traversing session id -> allowed"      0 compact-gate-check.sh "$(pc auto '../../escape')"
if [ "$(find "$cgt" | sort)" = "$before" ]; then
    pass=$((pass + 1)); echo "  ok: a traversing session id creates nothing"
else
    fail=$((fail + 1)); echo "  FAIL: a traversing session id wrote outside the gate directory"
fi

check "empty session id -> allowed"           0 compact-gate-check.sh "$(pc auto '')"
check "missing session id -> allowed"         0 compact-gate-check.sh "{\"trigger\":\"auto\",\"cwd\":\"$cgt\"}"

# Release valve: deferring for ever is worse than compacting without a checkpoint, so the gate
# gives up after MAX_BLOCKS consecutive blocks — and resets its counter when it does.
check_env "1st block under a valve of 1"      2 compact-gate-check.sh "$(pc auto s3)" WORKFLOW_COMPACT_GATE_MAX_BLOCKS=1
check_env "2nd attempt releases the valve"    0 compact-gate-check.sh "$(pc auto s3)" WORKFLOW_COMPACT_GATE_MAX_BLOCKS=1
check_env "counter reset -> blocks again"     2 compact-gate-check.sh "$(pc auto s3)" WORKFLOW_COMPACT_GATE_MAX_BLOCKS=1

# Token ceiling — the primary release valve. The PreCompact payload carries no token count,
# so the live context size is read from the tail of the transcript: the last assistant turn's
# usage, input + cache_read + cache_creation.
tx="$cgt/transcript.jsonl"
usage() { # usage <input> <cache-read> <cache-creation> -> one assistant transcript line
    printf '{"type":"assistant","message":{"usage":{"input_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s}}}\n' "$1" "$2" "$3"
}
pct() { # pct <session-id> <transcript-path> -> PreCompact payload carrying a transcript
    printf '{"session_id":"%s","trigger":"auto","cwd":"%s","transcript_path":"%s"}' "$1" "$cgt" "$2"
}

{ printf '{"type":"user","message":{"content":"hi"}}\n'; usage 2 100 50; usage 2 900 200; } > "$tx"
check_env "context over the ceiling -> allowed"   0 compact-gate-check.sh "$(pct t1 "$tx")" WORKFLOW_COMPACT_GATE_MAX_TOKENS=1000
check_env "context under the ceiling -> blocked"  2 compact-gate-check.sh "$(pct t2 "$tx")" WORKFLOW_COMPACT_GATE_MAX_TOKENS=100000
check_env "ceiling of 0 disables the valve"       2 compact-gate-check.sh "$(pct t3 "$tx")" WORKFLOW_COMPACT_GATE_MAX_TOKENS=0

# The LAST usage is the live size; an earlier, larger one is a compacted-away past. Reading the
# max — or the first — would release a session that has just been compacted back down.
{ usage 2 900 200; usage 2 100 50; } > "$cgt/shrunk.jsonl"
check_env "an earlier larger usage is ignored"    2 compact-gate-check.sh "$(pct t4 "$cgt/shrunk.jsonl")" WORKFLOW_COMPACT_GATE_MAX_TOKENS=1000

# An unreadable or unparseable transcript leaves the size unknown, which must fall through to
# the counter valves and block — never release, and never crash.
check_env "missing transcript -> blocked"         2 compact-gate-check.sh "$(pct t5 "$cgt/nope.jsonl")" WORKFLOW_COMPACT_GATE_MAX_TOKENS=1
printf 'not json at all\n{"type":"assistant","message":\n' > "$cgt/bad.jsonl"
check_env "malformed transcript -> blocked"       2 compact-gate-check.sh "$(pct t6 "$cgt/bad.jsonl")" WORKFLOW_COMPACT_GATE_MAX_TOKENS=1

# A readable size under the ceiling outranks the counter valves. They are proxies for "the
# context is getting dangerous"; letting a proxy overrule the direct measurement would release
# a few blocks past the trigger point every time, leaving the ceiling permanently unreachable.
check_env "readable size, 1st block"              2 compact-gate-check.sh "$(pct t7 "$tx")" WORKFLOW_COMPACT_GATE_MAX_BLOCKS=1 WORKFLOW_COMPACT_GATE_MAX_TOKENS=100000
check_env "block count cannot beat the ceiling"   2 compact-gate-check.sh "$(pct t7 "$tx")" WORKFLOW_COMPACT_GATE_MAX_BLOCKS=1 WORKFLOW_COMPACT_GATE_MAX_TOKENS=100000
check_env "elapsed time cannot beat it either"    2 compact-gate-check.sh "$(pct t7 "$tx")" WORKFLOW_COMPACT_GATE_MAX_DEFER_MIN=0 WORKFLOW_COMPACT_GATE_MAX_TOKENS=100000
# ... but with the size unreadable, the same counters must still release.
check_env "unreadable size, counter still fires"  0 compact-gate-check.sh "$(pct t7 "$cgt/nope.jsonl")" WORKFLOW_COMPACT_GATE_MAX_BLOCKS=1 WORKFLOW_COMPACT_GATE_MAX_TOKENS=100000

echo
echo "== compact-resume.sh =="
# SessionStart contract: always exit 0, stdout is injected into the session context.
rsm=$(mktemp -d)
resume() { # resume <session-id> <source> -> SessionStart payload
    printf '{"session_id":"%s","source":"%s","cwd":"%s"}' "$1" "$2" "$rsm"
}

check "not armed -> exits 0"                  0 compact-resume.sh "$(resume s1 startup)"
if [ -z "$(resume s1 startup | "$HOOKS/compact-resume.sh" 2>/dev/null)" ]; then
    pass=$((pass + 1)); echo "  ok: not armed -> prints nothing"
else
    fail=$((fail + 1)); echo "  FAIL: printed context in a repo that never opted in"
fi

mkdir -p "$rsm/.claude/.compact-gate/sessions"
check "armed -> exits 0"                      0 compact-resume.sh "$(resume s1 startup)"
# The model cannot derive its own session id, so this line is the only way it learns which
# file the gate is waiting for.
if resume s1 startup | "$HOOKS/compact-resume.sh" 2>/dev/null | grep -qF "$rsm/.claude/.compact-gate/sessions/s1.md"; then
    pass=$((pass + 1)); echo "  ok: armed -> prints this session's checkpoint path"
else
    fail=$((fail + 1)); echo "  FAIL: armed but the checkpoint path was not printed"
fi

printf 'phase: implement\nnext: run the tests\n' > "$rsm/.claude/.compact-gate/sessions/s1.md"
if resume s1 compact | "$HOOKS/compact-resume.sh" 2>/dev/null | grep -qF 'next: run the tests'; then
    pass=$((pass + 1)); echo "  ok: source=compact replays the checkpoint body"
else
    fail=$((fail + 1)); echo "  FAIL: source=compact did not replay the checkpoint"
fi

echo
echo "== context-size-warn.sh =="
# Contract: never blocks (always exit 0) and prints a PostToolUse additionalContext JSON
# object at most ONCE per threshold per session. Silence is the common path — a notice
# re-emitted on every tool call would become the context bloat it warns about.
ctw=$(mktemp -d); ctwtmp="$ctw/tmp"; mkdir -p "$ctwtmp"
ctx="$ctw/transcript.jsonl"
ptu() { # ptu <session-id> <transcript-path> -> PostToolUse payload
    printf '{"session_id":"%s","transcript_path":"%s","tool_name":"Bash"}' "$1" "$2"
}
# says <name> <session> <transcript> <needle|-> <VAR=VAL>... — asserts exit 0 and that stdout
# does (needle) or does not (-) contain the needle.
says() {
    local name="$1" sid="$2" txp="$3" needle="$4" out got
    shift 4
    out=$(printf '%s' "$(ptu "$sid" "$txp")" | env TMPDIR="$ctwtmp" "$@" "$HOOKS/context-size-warn.sh" 2>/dev/null)
    got=$?
    if [ "$got" != 0 ]; then
        fail=$((fail + 1)); echo "  FAIL: $name (hook must never block, got exit $got)"
    elif [ "$needle" = "-" ] && [ -n "$out" ]; then
        fail=$((fail + 1)); echo "  FAIL: $name (expected silence, got: $out)"
    elif [ "$needle" != "-" ] && ! grep -qF -- "$needle" <<<"$out"; then
        fail=$((fail + 1)); echo "  FAIL: $name (stdout missing '$needle')"
    else
        pass=$((pass + 1)); echo "  ok: $name"
    fi
}

{ printf '{"type":"user","message":{"content":"hi"}}\n'; usage 2 100 50; } > "$ctx"
says "under the notice line -> silent"        c1 "$ctx" -                 WORKFLOW_CTX_WARN=150000
says "kill switch -> silent"                  c2 "$ctx" -                 WORKFLOW_CTX_WARN=off
says "unreadable transcript -> silent"        c3 "$ctw/nope.jsonl" -      WORKFLOW_CTX_WARN=1
printf 'not json\n' > "$ctw/bad.jsonl"
says "malformed transcript -> silent"         c4 "$ctw/bad.jsonl" -       WORKFLOW_CTX_WARN=1
says "session id with a slash -> silent"      ../esc "$ctx" -             WORKFLOW_CTX_WARN=1

# Threshold crossings. The transcript's last assistant turn totals 152 tokens (2+100+50).
says "over the notice line -> speaks"         c5 "$ctx" "notice line"     WORKFLOW_CTX_WARN=100 WORKFLOW_CTX_ALERT=100000
says "same level again -> stays quiet"        c5 "$ctx" -                 WORKFLOW_CTX_WARN=100 WORKFLOW_CTX_ALERT=100000
says "escalates to alert -> speaks again"     c5 "$ctx" "alert line"      WORKFLOW_CTX_WARN=100 WORKFLOW_CTX_ALERT=150
says "alert repeats -> stays quiet"           c5 "$ctx" -                 WORKFLOW_CTX_WARN=100 WORKFLOW_CTX_ALERT=150
says "straight to alert on a new session"     c6 "$ctx" "alert line"      WORKFLOW_CTX_WARN=100 WORKFLOW_CTX_ALERT=150
# The notice must carry the measured number, not a generic nag.
says "reports the measured size"              c7 "$ctx" "152 tokens"      WORKFLOW_CTX_WARN=100 WORKFLOW_CTX_ALERT=100000
# Garbage thresholds fall back to the defaults rather than erroring or firing at 0.
says "garbage threshold -> defaults apply"    c8 "$ctx" -                 WORKFLOW_CTX_WARN=abc

rm -rf "$ctw"

rm -rf "$cgt" "$rsm"

echo
echo "== subagent-guard.sh =="
# Contract: no-op (exit 0) unless the payload carries agent_id — that field is present
# only on subagent-originated calls (see the hook's header comment for the evidence).
sg() { # sg <agent_id|""> <tool_name> <command-json-fragment> <cwd> -> PreToolUse payload
    if [ -n "$1" ]; then
        printf '{"agent_id":"%s","tool_name":"%s",%s,"cwd":"%s"}' "$1" "$2" "$3" "$4"
    else
        printf '{"tool_name":"%s",%s,"cwd":"%s"}' "$2" "$3" "$4"
    fi
}

tsg=$(mktemp -d)
GC='"tool_input":{"command":"git commit -m x"}'
check "main session git commit -> allowed"        0 subagent-guard.sh "$(sg ""    Bash "$GC" "$tsg")"
check "subagent git commit -> blocked"            2 subagent-guard.sh "$(sg sub1 Bash "$GC" "$tsg")"
check "subagent git status -> allowed"             0 subagent-guard.sh "$(sg sub1 Bash '"tool_input":{"command":"git status"}' "$tsg")"
check "subagent chained git push -> blocked"       2 subagent-guard.sh "$(sg sub1 Bash '"tool_input":{"command":"ls && git push origin x"}' "$tsg")"
check "subagent git -C dir stash -> blocked"       2 subagent-guard.sh "$(sg sub1 Bash '"tool_input":{"command":"git -C sub stash"}' "$tsg")"
check "subagent git branch (not denied) -> allowed" 0 subagent-guard.sh "$(sg sub1 Bash '"tool_input":{"command":"git branch feature-x"}' "$tsg")"
check_stderr "commit block names the verbs and the orchestrator" 2 subagent-guard.sh \
    "$(sg sub1 Bash "$GC" "$tsg")" "state-changing git"
check_stderr "commit block says what to do instead" 2 subagent-guard.sh \
    "$(sg sub1 Bash "$GC" "$tsg")" "Report the need back to the orchestrator"
check_no_jq "valid payload allowed without jq"     0 subagent-guard.sh "$(sg sub1 Bash "$GC" "$tsg")"

# (b) project-configured extra deny patterns: .claude/subagent-deny.txt, opt-in per project.
mkdir -p "$tsg/.claude"
printf 'npm[[:space:]]+run[[:space:]]+.*lang\n# a comment\n\nrm[[:space:]]+-rf[[:space:]]+/\n' > "$tsg/.claude/subagent-deny.txt"
check "subagent-deny pattern match -> blocked"     2 subagent-guard.sh "$(sg sub1 Bash '"tool_input":{"command":"npm run oss:lang"}' "$tsg")"
check "subagent-deny non-match -> allowed"         0 subagent-guard.sh "$(sg sub1 Bash '"tool_input":{"command":"npm run build"}' "$tsg")"
check_stderr "deny-pattern message cites the pattern and file" 2 subagent-guard.sh \
    "$(sg sub1 Bash '"tool_input":{"command":"npm run oss:lang"}' "$tsg")" ".claude/subagent-deny.txt"
tsg_bare=$(mktemp -d)
check "no deny file -> allowed"                    0 subagent-guard.sh "$(sg sub1 Bash '"tool_input":{"command":"npm run oss:lang"}' "$tsg_bare")"

# (c) the compaction checkpoint is never a subagent's to write.
CG_PATH="\"tool_input\":{\"file_path\":\"$tsg/.claude/.compact-gate/sessions/s1.md\"}"
UNRELATED_PATH="\"tool_input\":{\"file_path\":\"$tsg/src/a.ts\"}"
check "subagent write to compact-gate -> blocked"  2 subagent-guard.sh "$(sg sub1 Write "$CG_PATH" "$tsg")"
check "main session write to compact-gate -> allowed" 0 subagent-guard.sh "$(sg "" Write "$CG_PATH" "$tsg")"
check "subagent edit to compact-gate -> blocked"   2 subagent-guard.sh "$(sg sub1 Edit "$CG_PATH" "$tsg")"
check "subagent multiedit to compact-gate -> blocked" 2 subagent-guard.sh "$(sg sub1 MultiEdit "$CG_PATH" "$tsg")"
check "subagent write to unrelated file -> allowed" 0 subagent-guard.sh "$(sg sub1 Write "$UNRELATED_PATH" "$tsg")"
check_stderr "compact-gate block names the checkpoint path" 2 subagent-guard.sh \
    "$(sg sub1 Write "$CG_PATH" "$tsg")" ".claude/.compact-gate/**"

# Tool types this hook does not gate at all must stay untouched.
check "subagent Read tool -> allowed (not gated)"  0 subagent-guard.sh "$(sg sub1 Read '"tool_input":{"file_path":"'"$tsg"'/x"}' "$tsg")"

rm -rf "$tsg" "$tsg_bare"

echo
echo "== added-line-rules-check.sh =="
# Contract: SubagentStop payload in, no-op unless <root>/.claude/added-line-rules.txt exists;
# scope is ADDED lines only (git diff -U0, plus untracked new files matching a rule's glob).
alr=$(mktemp -d)
(
    cd "$alr" || exit 1
    git init -q .
    git config user.email t@t.t; git config user.name t
    mkdir -p src
    printf 'const a = 1;\n// pre-existing comment, never touched by the diff\n' > src/a.ts
    git add src/a.ts
    git commit -qm init
) >/dev/null 2>&1

al() { # al <agent_id> -> SubagentStop payload
    printf '{"agent_id":"%s","cwd":"%s"}' "$1" "$alr"
}

check "no rules file -> allowed"                   0 added-line-rules-check.sh "$(al sub1)"

mkdir -p "$alr/.claude"
printf '# comment line, ignored\n\nsrc/*.ts\t//\tno // comments\n' > "$alr/.claude/added-line-rules.txt"

check "rules present, no diff yet -> allowed"      0 added-line-rules-check.sh "$(al sub1)"
check "pre-existing // line untouched -> allowed"  0 added-line-rules-check.sh "$(al sub1)"

printf 'const a = 1;\n// pre-existing comment, never touched by the diff\n// newly added comment\n' > "$alr/src/a.ts"
check "newly added // line -> blocked"             2 added-line-rules-check.sh "$(al sub1)"
check_stderr "block lists file:line and the message" 2 added-line-rules-check.sh "$(al sub1)" \
    "src/a.ts:3: no // comments"

printf 'const a = 1;\n// pre-existing comment, never touched by the diff\nconst b = 2;\n' > "$alr/src/a.ts"
check "added line that does not match -> allowed"  0 added-line-rules-check.sh "$(al sub1)"
# Stop (main session): same scan, but stop_hook_active lets the second stop through.
printf 'const a = 1;\n// pre-existing comment, never touched by the diff\n// main-session comment\n' > "$alr/src/a.ts"
check "Stop, added // line -> blocked"             2 added-line-rules-check.sh "$(printf '{"hook_event_name":"Stop","stop_hook_active":false,"cwd":"%s"}' "$alr")"
check "Stop, stop_hook_active -> allowed (no loop)" 0 added-line-rules-check.sh "$(printf '{"hook_event_name":"Stop","stop_hook_active":true,"cwd":"%s"}' "$alr")"
check "SubagentStop, stop_hook_active -> allowed (no loop)" 0 added-line-rules-check.sh "$(printf '{"hook_event_name":"SubagentStop","stop_hook_active":true,"agent_id":"s","cwd":"%s"}' "$alr")"
export TMPDIR_SAVE="${TMPDIR:-}"; TMPDIR=$(mktemp -d); export TMPDIR
stopj() { printf '{"hook_event_name":"Stop","stop_hook_active":false,"session_id":"%s","cwd":"%s"}' "$1" "$alr"; }
check "Stop, session first sight -> blocked"       2 added-line-rules-check.sh "$(stopj s1)"
check "Stop, same violations next turn -> allowed" 0 added-line-rules-check.sh "$(stopj s1)"
check "Stop, other session -> blocked"             2 added-line-rules-check.sh "$(stopj s2)"
printf 'const a = 1;\n// pre-existing comment, never touched by the diff\n// main-session comment\n// another one\n' > "$alr/src/a.ts"
check "Stop, violation set changed -> blocked"     2 added-line-rules-check.sh "$(stopj s1)"
rm -rf "$TMPDIR"; if [ -n "$TMPDIR_SAVE" ]; then TMPDIR="$TMPDIR_SAVE"; else unset TMPDIR; fi
printf 'const a = 1;\n// pre-existing comment, never touched by the diff\nconst b = 2;\n' > "$alr/src/a.ts"

printf 'const c = 1;\n// a bad new file\n' > "$alr/src/c.ts"
check "untracked new file matching glob -> blocked" 2 added-line-rules-check.sh "$(al sub1)"
rm -f "$alr/src/c.ts"

printf '// a bad new file, wrong extension\n' > "$alr/README.md"
check "untracked file not matching any glob -> allowed" 0 added-line-rules-check.sh "$(al sub1)"
rm -f "$alr/README.md"

check_no_jq "valid payload allowed without jq"     0 added-line-rules-check.sh "$(al sub1)"

rm -rf "$alr"

echo "agent-status-record.sh"
asr=$(mktemp -d "${TMPDIR:-/tmp}/wfk-asr.XXXXXX")
asr_in() { jq -nc --arg c "$asr" --arg id "$1" '{cwd:$c, agent_id:$id, agent_type:"builder", last_assistant_message:"done"}'; }
check "status record: valid payload exits 0" 0 agent-status-record.sh "$(asr_in ag-1_x)"
f="$asr/.claude/.scratch/agents/ag-1_x.json"
if [ -f "$f" ] && jq -e '.agent_id == "ag-1_x" and .agent_type == "builder" and .last_message_tail == "done" and (.stopped_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z$"))' "$f" >/dev/null; then
    pass=$((pass + 1)); echo "  ok: status record file has the right fields"
else
    fail=$((fail + 1)); echo "  FAIL: status record file missing or wrong fields"
fi
long=$(head -c 2000 /dev/zero | tr '\0' 'x')
printf '%s' "$(jq -nc --arg c "$asr" --arg m "$long" '{cwd:$c, agent_id:"ag-long", agent_type:"scout", last_assistant_message:$m}')" | "$HOOKS/agent-status-record.sh" >/dev/null 2>&1
[ "$(jq -r '.last_message_tail | length' "$asr/.claude/.scratch/agents/ag-long.json" 2>/dev/null)" = "600" ] \
    && { pass=$((pass + 1)); echo "  ok: last_message_tail capped at 600 chars"; } \
    || { fail=$((fail + 1)); echo "  FAIL: last_message_tail not capped at 600 chars"; }
check "status record: malicious agent_id exits 0" 0 agent-status-record.sh "$(asr_in '../../evil/$(id)')"
if [ -f "$asr/.claude/.scratch/agents/evilid.json" ] && [ ! -e "$asr/evil" ] && [ ! -e "$asr/.claude/evil" ]; then
    pass=$((pass + 1)); echo "  ok: malicious agent_id sanitized into the agents dir"
else
    fail=$((fail + 1)); echo "  FAIL: malicious agent_id escaped or not sanitized"
fi
before=$(find "$asr" -type f | wc -l)
check "status record: missing agent_id exits 0" 0 agent-status-record.sh "$(jq -nc --arg c "$asr" '{cwd:$c, agent_type:"builder"}')"
[ "$(find "$asr" -type f | wc -l)" = "$before" ] \
    && { pass=$((pass + 1)); echo "  ok: missing agent_id writes nothing"; } \
    || { fail=$((fail + 1)); echo "  FAIL: missing agent_id wrote a file"; }
check "status record: garbage stdin exits 0" 0 agent-status-record.sh "not json"
check_no_jq "status record: no jq exits 0" 0 agent-status-record.sh "$(asr_in ag-nojq)"
[ ! -e "$asr/.claude/.scratch/agents/ag-nojq.json" ] \
    && { pass=$((pass + 1)); echo "  ok: no jq writes nothing"; } \
    || { fail=$((fail + 1)); echo "  FAIL: no jq still wrote a file"; }
rm -rf "$asr"

echo "agents/*.md"
for a in builder refuter scout; do
    af="$HERE/../agents/$a.md"
    fm=$(awk 'NR==1 && $0!="---"{exit} NR>1 && $0=="---"{exit} NR>1{print}' "$af" 2>/dev/null)
    tools=$(sed -n 's/^tools:[[:space:]]*//p' <<<"$fm")
    if grep -q "^name: $a$" <<<"$fm" && grep -q '^description: .' <<<"$fm" \
        && grep -qE '^model: (haiku|sonnet|opus)$' <<<"$fm" && [ -n "$tools" ] \
        && ! grep -qwE 'Agent|Task' <<<"$tools"; then
        pass=$((pass + 1)); echo "  ok: agents/$a.md frontmatter valid, no Agent/Task tool"
    else
        fail=$((fail + 1)); echo "  FAIL: agents/$a.md frontmatter invalid or grants Agent/Task"
    fi
done

echo
echo "hooks: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
