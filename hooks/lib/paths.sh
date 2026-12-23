# shellcheck shell=bash
# Sourced by the hooks. On Windows, Claude Code sends C:\dir and commands use C:/dir; Git Bash, which
# runs the hooks, writes both as /c/dir. One form at the entry keeps every comparison and every walk
# to the parent folders the same on all systems.

# posix_path <path>: a Windows path the way Git Bash writes it, any other path unchanged. Empty when
# it cannot be converted.
posix_path() {
    case "$1" in
        [A-Za-z]:[/\\]*|\\\\*) cygpath -u "$1" 2>/dev/null ;;
        *)                      printf '%s' "$1" ;;
    esac
}

# is_root <dir>: true where a walk to the parent folders ends. `dirname` stays at // for a Windows
# network path and at . for a relative one, and never reaches / from there.
is_root() {
    case "$1" in
        /|//|.) return 0 ;;
    esac
    return 1
}
