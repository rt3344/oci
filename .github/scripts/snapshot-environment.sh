#!/usr/bin/env bash
# Create and publish one immutable snapshot generation.
#
# The implementation lives in snapshotctl.py / snapshot/*.py.  This wrapper
# keeps the historical entry point (the workflow calls this file, sometimes in
# the background and sometimes synchronously) and the historical contract:
#
#   * rc=0 when the release was published, or when the run-end env-sync branch
#     became durable even if release upload later failed (the branch already
#     holds the final state);
#   * rc=1 when nothing durable was saved (packaging failed and the branch push
#     could not cover it), so the workflow surfaces the failure instead of
#     pretending;
#   * $RUNNER_TEMP/snapshot-env.durable is written by snapshotctl.py only when
#     the branch push runs and succeeds; since R4067 it is a diagnostic /
#     compatibility marker only (the relay no longer waits for it; durable
#     recovery intents live in loop-controller state).
#   * the 30s advisory and the non-opencode 60s budget are printed here.
#
# Environment knobs (all optional):
#   SPLIT_SIZE / SNAPSHOT_SPLIT_SIZE      object size limit (default 256m)
#   SNAPSHOT_KEEP_GENERATIONS             generations retained (default 2)
#   SNAPSHOT_ENV_FULL_CAPTURE             auto (default) | always | never
#   SNAPSHOT_ENV_PACK_INTERVAL_HOURS      carry window for the env package
#   SNAPSHOT_DISABLE_ENV_SYNC=1           skip the branch push (debug only)
#   ENV_ALLOW_STALE_RELEASE               restore-side break-glass (not used here)
set +e

HERE="$(cd "$(dirname "$0")" && pwd)"
: "${SESSIONS_DIR:?SESSIONS_DIR must be set}"
: "${TARGETS_DIR:?TARGETS_DIR must be set}"
: "${SESSIONS_REPO:?SESSIONS_REPO must be set}"

# R2766/R4067: the relay no longer waits for this marker, but remove a stale
# marker before doing any work so any compatibility reader only observes this
# run's branch-push result.
rm -f "${RUNNER_TEMP:-/tmp}/snapshot-env.durable" 2>/dev/null || true

# R3226: the OpenCode step can return while its bridge daemon is still alive.
# Its interval env-sync would push another branch commit after our run-end push,
# and the release packed below would then be stale for the next restore. Stop
# leftovers first; on a normal round this is a no-op. GITHUB_ACTIONS gates the
# process scan so a local snapshot never kills a developer's OpenCode.
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  bash "$HERE/stop-stale-bridges.sh" || true
fi

python3 "$HERE/snapshotctl.py" snapshot "$@"
rc=$?
if [ "$rc" != 0 ]; then
  echo "::error::snapshot generation was not published (rc=$rc); the previous generation remains authoritative"
fi
exit "$rc"
