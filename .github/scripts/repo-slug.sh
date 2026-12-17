#!/usr/bin/env bash
# repo-slug.sh — R3947: resolve owner/repo from a git remote instead of pinning
# a repository slug in every ops script.
#
# The sessions/CI pair has already moved owners twice. A literal `owner/repo`
# then silently clones, uploads or probes the old repository; R3845 fixed the
# literals by hand, and R3947 removes the need to do that again.
#
# These helpers are pure and offline: they only parse a URL/path or read
# `git remote get-url origin`.
#
# Usage (source):
#   . "$(dirname "$0")/repo-slug.sh"
#   slug=$(github_slug_from_dir "$SESSIONS_DIR") || die "..."
#
# `repo_slug_from_url` accepts any remote form because the destructive-reset
# regression uses local bare remotes. `github_slug_from_url` is the stricter
# form for deriving production defaults: it only accepts github.com, so a local
# path can never become a push target.

repo_slug_from_url() {
  local raw="${1:-}" path name parent
  [ -n "$raw" ] || return 1
  raw="${raw%%[[:space:]]*}"
  raw="${raw%%\?*}"
  raw="${raw%%#*}"
  raw="${raw%/}"
  raw="${raw%.git}"
  case "$raw" in
    *://*) path="${raw#*://}" ;;
    *@*:*) path="${raw#*@}"; path="${path#*:}" ;;
    *) path="$raw" ;;
  esac
  path="${path%/}"
  case "$path" in
    */*) ;;
    *) return 1 ;;
  esac
  name="${path##*/}"
  parent="${path%/*}"
  parent="${parent##*/}"
  [ -n "$parent" ] && [ -n "$name" ] || return 1
  printf '%s/%s\n' "$parent" "$name" \
    | grep -qxE '[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+' || return 1
  printf '%s/%s\n' "$parent" "$name"
}

github_slug_from_url() {
  local raw="${1:-}" rest host
  [ -n "$raw" ] || return 1
  raw="${raw%%[[:space:]]*}"
  case "$raw" in
    *://*) rest="${raw#*://}"; rest="${rest%%/*}" ;;
    *@*:*) rest="${raw#*@}"; rest="${rest%%:*}" ;;
    *) return 1 ;;
  esac
  rest="${rest##*@}"
  host="${rest%%:*}"
  case "$host" in
    github.com|www.github.com) ;;
    *) return 1 ;;
  esac
  repo_slug_from_url "$raw"
}

github_slug_from_dir() {
  local dir="${1:-}" url
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  url=$(git -C "$dir" remote get-url origin 2>/dev/null) || return 1
  github_slug_from_url "$url"
}
