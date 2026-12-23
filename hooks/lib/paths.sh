# shellcheck shell=bash
# Sourced by the hooks: file paths as Windows writes them, next to the POSIX ones.

# is_absolute <path>
is_absolute() {
    case "$1" in /*|[A-Za-z]:[/\\]*) return 0 ;; esac
    return 1
}

# slashed <path> — a drive path with forward slashes, the only form the hooks compare; any other
# path unchanged, since a backslash is a legal character in a POSIX file name.
slashed() {
    case "$1" in
        [A-Za-z]:\\*) printf '%s' "${1//\\//}" ;;
        *)            printf '%s' "$1" ;;
    esac
}

# parent <path> — its directory; empty at the top, where `dirname` returns the same path again:
# `/`, and `D:` or `D:/` on Windows.
parent() {
    local up
    up=$(dirname "$1")
    [ "$up" = "$1" ] || [ "$up" = . ] || printf '%s' "$up"
}
