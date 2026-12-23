#!/usr/bin/env bash
# Scratch: how often does the commit hook give another answer for the same input, and what does it say.
set -u
HOOKS="$(cd "$(dirname "$0")/.." && pwd)/hooks"
new_repo() {
    local d; d=$(mktemp -d)
    ( cd "$d" && git init -q . && git config user.email t@t.t && git config user.name t &&
      echo x > README.md && git add README.md && git commit -qm init &&
      mkdir -p src && echo "const c = 3;" > src/c.ts && git add src/c.ts ) >/dev/null 2>&1
    printf '%s' "$d"
}
repo=$(new_repo); plain=$(new_repo); mkdir -p "$repo/.claude/.commit-gate"
echo "repo=$repo plain=$plain bash=$BASH_VERSION"
bad=0
run() { # <n> <want> <command> <hook flags>
    local json out got
    json=$(printf '{"tool_input":{"command":"%s"},"cwd":"%s"}' "$3" "$plain")
    out=$(printf '%s' "$json" | "$HOOKS/commit-gate-check.sh" 2>&1); got=$?
    [ "$got" = "$2" ] && return
    bad=$((bad + 1)); echo "#$1 want $2 got $got for: $3"; echo "  output: <$out>"
    printf '%s' "$json" | bash -x "$HOOKS/commit-gate-check.sh" 2>&1 | tail -n 5
}
for n in $(seq 1 "$1"); do
    run "$n" 0 "git commit -m 'reuse -C $repo here'"
    run "$n" 0 "git commit -m x"
done
echo "runs: $((2 * $1)) different answers: $bad"
exit 0
