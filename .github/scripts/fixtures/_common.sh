# shellcheck shell=bash
# Shared primitives for the offline fixtures under fixtures/.
#
# Fixtures are test-only: runtime scripts never source this directory. Keeping
# the file-writing rules in one place lets the domain libraries stay declarative
# and makes a new fixture use the same path/JSON semantics as the existing ones.

fx_die() {
  printf 'fixture: %s\n' "$*" >&2
  return 2
}

# fx_write <path> [content]
#   no content / "-" -> copy stdin
#   other            -> write one line (callers pass compact JSON or a token)
fx_write() {
  local path="$1" dir
  [ -n "$path" ] || { fx_die "empty fixture path"; return 2; }
  dir="${path%/*}"
  if [ "$dir" = "$path" ]; then
    dir="."
  elif [ -z "$dir" ]; then
    dir="/"
  fi
  if [ "$dir" != "." ] && [ ! -d "$dir" ]; then
    mkdir -p "$dir" || return 1
  fi
  if [ "$#" -lt 2 ] || [ "${2:-}" = "-" ]; then
    cat > "$path"
  else
    printf '%s\n' "$2" > "$path"
  fi
}

# fx_dir <dir>
# Creates the directory so callers never repeat mkdir -p at a fixture site.
fx_dir() {
  [ -n "${1:-}" ] || { fx_die "empty fixture dir"; return 2; }
  [ -d "$1" ] || mkdir -p "$1"
}
