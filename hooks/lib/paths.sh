# shellcheck shell=bash
# Sourced by the hooks. On Windows, Claude Code sends C:\dir and commands use C:/dir; Git Bash, which
# runs the hooks, writes both as /c/dir. One form at the entry keeps every comparison and every walk
# to the parent folders the same on all systems.

# posix_path <path>: a Windows path the way Git Bash writes it, empty when it cannot be converted.
# Any other path, and any path on a system without cygpath, is unchanged.
posix_path() {
    case "$1" in
        [A-Za-z]:[/\\]*|\\\\*)
            if command -v cygpath >/dev/null 2>&1; then cygpath -u "$1" 2>/dev/null; return; fi ;;
    esac
    printf '%s' "$1"
}

# parent_dir <dir>: the parent folder. Unlike `dirname`, a Windows network path (//server/share) ends
# at / as every other full path does; `dirname` stays at //.
parent_dir() {
    case "$1" in
        */*) set -- "${1%/*}"; printf '%s' "${1:-/}" ;;
        *) printf . ;;
    esac
}

# is_root <dir>: true where a walk to the parent folders ends: at / or, from a relative path, at .
# A walk writes "${d%/}/name": at / a plain "$d/name" is //name, a network path on Windows, which now
# and then reports one that does not exist as found.
is_root() {
    case "$1" in
        /|//|.) return 0 ;;
    esac
    return 1
}
