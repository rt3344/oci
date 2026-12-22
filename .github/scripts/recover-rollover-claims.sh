#!/usr/bin/env bash
# R2766: recover rollover requests orphaned by an abruptly killed bridge.
#
# The tg-bridge claims a durable request with an atomic rename:
#   ses_x.json -> ses_x.json.claimed-<bot>-<pid>
# so sibling bridge instances cannot consume it twice. If the watcher kills the
# whole OpenCode process mid-rollover (a quota 429 is exactly what ends these
# rounds), the claimed file survives but the consumer only scans
# `ses_<id>.json`, so the request would be lost forever. The successor then
# restores a front session with no pending request and automatic rollover
# silently stops even though the user never cancelled it.
#
# This runs in failure_guard, i.e. after the OpenCode process (and therefore
# every bridge) has exited and before the run-end snapshot starts. At that
# point no live process can own a claim, so:
#   * claimed file without a base file -> put it back (request stays durable);
#   * claimed file whose base exists    -> drop the duplicate claim.
# Base request files are never modified. Safe to run with no directory/files.
set +e
REQ_DIR="${ROLLOVER_REQUEST_DIR:-${HOME:-/root}/.config/opencode/rollover-requests}"
# R3053（D6）：Actions 日志所有人可读；文件名里的完整 ses_ id 不能原样 echo。
# 与 write-rollover-requests.sh / bot-sessions-active.sh 用同一 8 字符截断口径。
redact_sid() {
  if [[ "$1" =~ ^(ses_[A-Za-z0-9_-]{4})[A-Za-z0-9_-]+$ ]]; then
    printf '%s…' "${BASH_REMATCH[1]}"
  else
    printf '%s' "$1"
  fi
}
# 日志里传的是 claim 文件名而不是裸 sid；先剥掉 .json/.claimed-* 后缀再交给
# 同一个 redact_sid，避免为了适配文件名另写一份口径。
claim_sid() { basename "$1" | sed -E 's/^(ses_[A-Za-z0-9_-]+)\.json.*$/\1/'; }
[ -d "$REQ_DIR" ] || exit 0
recovered=0
dropped=0
for f in "$REQ_DIR"/*.json.claimed-*; do
  [ -e "$f" ] || continue
  base="${f%%.claimed-*}"
  if [ -e "$base" ]; then
    rm -f "$f" 2>/dev/null && dropped=$((dropped + 1))
    echo "dropped duplicate claimed rollover request: $(redact_sid "$(claim_sid "$f")")"
  elif mv -f "$f" "$base" 2>/dev/null; then
    recovered=$((recovered + 1))
    echo "recovered orphaned rollover claim: $(redact_sid "$(claim_sid "$f")") -> $(redact_sid "$(claim_sid "$base")")"
  else
    echo "::warning::could not recover orphaned rollover claim $(redact_sid "$(claim_sid "$f")")"
  fi
done
[ "$recovered" -gt 0 ] && echo "rollover claims recovered=$recovered dropped=$dropped"
exit 0
