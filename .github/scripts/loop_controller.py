#!/usr/bin/env python3
"""Single durable loop controller for the iterate CI loop.

Decision table (schema v1):
  healthy             -> clear recovery/no-progress, relay a normal round
  quota_free_limit    -> actionable durable recovery intent -> one recovery run
                         no actionable action (owner-not-actionable / none /
                         expired / attempts exhausted) -> pause, never relay
  rate_limit          -> bounded retry with backoff, then pause
  transport_error     -> bounded retry with backoff, then pause
  internal_error      -> bounded retry with backoff, then pause
  auth_error          -> pause for operator action
  aborted             -> pause unless a validated successor was handed off
  infra_error         -> bounded retry from persistent state; quota counters
                         and an active recovery intent are left untouched

The state lives outside $HOME snapshots.  The production backend is GitHub
Contents API on a dedicated branch (optimistic concurrency via file sha); a
file backend with atomic replace is provided for offline tests.  A relay is
only emitted together with an idempotency key
(run_id, outcome_id, recovery_id).  Every branch writes at most one successor.
"""
from __future__ import annotations

import argparse
import base64
import copy
import fcntl
import hashlib
import json
import os
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Callable

from round_outcome import (
    OutcomeError,
    SESSION_RE,
    canonicalize_outcome,
    is_alias_provider,
    load_outcome,
    write_json_atomic,
)

SCHEMA_VERSION = 1
DEFAULT_TTL = 900
DEFAULT_MAX_ATTEMPTS = 3
DEFAULT_NO_PROGRESS_MAX = 3
DEFAULT_INFRA_MAX = 3
DEFAULT_BACKOFF_BASE = 30
RELAYABLE_ACTIONS = {"relay", "recover", "retry", "retry_infra"}


class StateStoreError(RuntimeError):
    def __init__(self, code: str, message: str, status: int | None = None, retryable: bool = False):
        super().__init__(message)
        self.code = code
        self.status = status
        self.retryable = retryable


class StateConflict(StateStoreError):
    def __init__(self, message: str = "state compare-and-swap conflict"):
        super().__init__("state_conflict", message, status=409, retryable=True)


class FileStateStore:
    """Atomic local CAS store; used by offline tests and emergency local runs."""

    def __init__(self, path: str | os.PathLike[str]):
        self.path = Path(path)
        self.lock_path = self.path.with_name(self.path.name + ".lock")

    def _read_token(self) -> tuple[dict[str, Any] | None, str | None]:
        try:
            raw = self.path.read_bytes()
        except FileNotFoundError:
            return None, None
        except Exception as exc:
            raise StateStoreError("state_read_failed", str(exc), retryable=True) from exc
        token = hashlib.sha256(raw).hexdigest()
        try:
            obj = json.loads(raw.decode("utf-8"))
        except Exception as exc:
            raise StateStoreError("state_corrupt", f"invalid controller state JSON: {exc}") from exc
        if not isinstance(obj, dict):
            raise StateStoreError("state_corrupt", "controller state is not a JSON object")
        return obj, token

    def load(self) -> tuple[dict[str, Any] | None, str | None]:
        if not self.lock_path.parent.exists():
            return None, None
        return self._read_token()

    def save(self, expected_token: str | None, state: dict[str, Any]) -> str | None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with open(self.lock_path, "a+", encoding="utf-8") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            try:
                _, current = self._read_token()
                if current != expected_token:
                    raise StateConflict()
                data = (json.dumps(state, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8")
                fd, tmp = tempfile.mkstemp(prefix=f".{self.path.name}.", dir=str(self.path.parent))
                try:
                    with os.fdopen(fd, "wb") as fh:
                        fh.write(data)
                        fh.flush()
                        os.fsync(fh.fileno())
                    os.replace(tmp, self.path)
                finally:
                    try:
                        if os.path.exists(tmp):
                            os.unlink(tmp)
                    except OSError:
                        pass
                return hashlib.sha256(data).hexdigest()
            finally:
                fcntl.flock(lock.fileno(), fcntl.LOCK_UN)


class GitHubContentsStore:
    """Small persistent state file on a dedicated branch via Contents API CAS."""

    def __init__(
        self,
        repo: str,
        token: str,
        branch: str = "ci-control-state",
        path: str = ".opencode-ci/loop/state.json",
        api_base: str = "https://api.github.com",
        timeout: int = 25,
    ):
        if not repo or "/" not in repo:
            raise StateStoreError("state_repo_missing", "control state repository is not configured")
        if not token:
            raise StateStoreError("state_token_missing", "GH_TOKEN is required for GitHub control state")
        self.repo = repo
        self.token = token
        self.branch = branch or "ci-control-state"
        self.path = path.lstrip("/") or ".opencode-ci/loop/state.json"
        self.api_base = api_base.rstrip("/")
        self.timeout = timeout
        self._branch_ready = False

    def _request(self, method: str, url: str, body: dict[str, Any] | None = None) -> tuple[int, Any]:
        data = None
        if body is not None:
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        req.add_header("Accept", "application/vnd.github+json")
        req.add_header("X-GitHub-Api-Version", "2022-11-28")
        req.add_header("User-Agent", "iterate-loop-controller")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                try:
                    payload = json.loads(raw) if raw else None
                except Exception:
                    payload = raw
                return resp.status, payload
        except urllib.error.HTTPError as exc:
            raw = ""
            try:
                raw = exc.read().decode("utf-8", errors="replace")
            except Exception:
                pass
            payload: Any = raw
            try:
                payload = json.loads(raw) if raw else None
            except Exception:
                pass
            if exc.code == 404:
                return 404, payload
            if exc.code == 403:
                msg = str(payload.get("message") or "") if isinstance(payload, dict) else ""
                raise StateStoreError("api_403", f"GitHub API 403: {msg[:180]}", status=403, retryable=False) from exc
            if exc.code in (409, 422):
                raise StateConflict(f"GitHub CAS conflict ({exc.code})") from exc
            if exc.code >= 500 or exc.code == 429:
                raise StateStoreError(f"api_{exc.code}", f"GitHub API {exc.code}", status=exc.code, retryable=True) from exc
            raise StateStoreError(f"api_{exc.code}", f"GitHub API {exc.code}", status=exc.code) from exc
        except Exception as exc:
            raise StateStoreError("api_network", f"GitHub API network error: {exc}", retryable=True) from exc

    def _ensure_branch(self) -> None:
        if self._branch_ready:
            return
        ref_url = f"{self.api_base}/repos/{self.repo}/git/ref/heads/{urllib.parse.quote(self.branch, safe='')}"
        status, _ = self._request("GET", ref_url)
        if status == 200:
            self._branch_ready = True
            return
        main_url = f"{self.api_base}/repos/{self.repo}/git/ref/heads/main"
        status, payload = self._request("GET", main_url)
        if status != 200 or not isinstance(payload, dict) or not payload.get("object", {}).get("sha"):
            raise StateStoreError("branch_create_failed", "cannot resolve main SHA to create control-state branch")
        sha = payload["object"]["sha"]
        try:
            status, _ = self._request(
                "POST",
                f"{self.api_base}/repos/{self.repo}/git/refs",
                {"ref": f"refs/heads/{self.branch}", "sha": sha},
            )
        except StateConflict:
            status = 422
        if status not in (200, 201, 422):
            raise StateStoreError("branch_create_failed", f"cannot create control-state branch (status={status})")
        self._branch_ready = True

    def _contents_url(self) -> str:
        return f"{self.api_base}/repos/{self.repo}/contents/{urllib.parse.quote(self.path, safe='/')}"

    def load(self) -> tuple[dict[str, Any] | None, str | None]:
        self._ensure_branch()
        url = self._contents_url() + "?ref=" + urllib.parse.quote(self.branch, safe="")
        status, payload = self._request("GET", url)
        if status == 404:
            return None, None
        if status != 200 or not isinstance(payload, dict):
            raise StateStoreError("state_read_failed", f"unexpected contents response status={status}")
        if isinstance(payload.get("content"), str):
            try:
                raw = base64.b64decode(payload["content"]).decode("utf-8")
                obj = json.loads(raw)
            except Exception as exc:
                raise StateStoreError("state_corrupt", f"invalid controller state JSON: {exc}") from exc
        elif isinstance(payload.get("download_url"), str):
            status2, payload2 = self._request("GET", payload["download_url"])
            if status2 != 200 or not isinstance(payload2, dict):
                raise StateStoreError("state_read_failed", "download_url state read failed")
            obj = payload2
        else:
            raise StateStoreError("state_read_failed", "contents response has no inline content")
        if not isinstance(obj, dict):
            raise StateStoreError("state_corrupt", "controller state is not a JSON object")
        sha = payload.get("sha")
        return obj, str(sha) if sha else None

    def save(self, expected_token: str | None, state: dict[str, Any]) -> str | None:
        self._ensure_branch()
        raw = (json.dumps(state, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8")
        body: dict[str, Any] = {
            "message": "chore(ci): update loop controller state",
            "content": base64.b64encode(raw).decode("ascii"),
            "branch": self.branch,
        }
        if expected_token:
            body["sha"] = expected_token
        status, payload = self._request("PUT", self._contents_url(), body)
        if status not in (200, 201) or not isinstance(payload, dict):
            raise StateStoreError("state_write_failed", f"unexpected contents put status={status}")
        content = payload.get("content")
        if isinstance(content, dict) and content.get("sha"):
            return str(content["sha"])
        return expected_token


def _env_int(name: str, default: int, minimum: int = 1) -> int:
    try:
        value = int(str(os.environ.get(name, "")).strip())
        return value if value >= minimum else default
    except Exception:
        return default


def empty_state(now: int) -> dict[str, Any]:
    return {
        "schema_version": SCHEMA_VERSION,
        "loop": "running",
        "active_run": None,
        "last_outcome": {},
        "recovery": None,
        "no_progress_streak": 0,
        "recovery_attempts": 0,
        "error_retry_count": 0,
        "infra_retry_count": 0,
        "paused_reason": None,
        "paused_at": 0,
        "backoff_until": 0,
        "dispatched_keys": {},
        "seen_outcomes": [],
        "decisions": [],
        "updated_at": now,
    }


def _normalize_state(state: dict[str, Any] | None, now: int) -> dict[str, Any]:
    base = empty_state(now)
    if not isinstance(state, dict):
        return base
    for key, value in base.items():
        if key not in state:
            state[key] = value
    if state.get("schema_version") != SCHEMA_VERSION:
        raise StateStoreError("state_schema", f"unsupported controller state schema: {state.get('schema_version')}")
    if state.get("loop") not in ("running", "paused", "recovering"):
        state["loop"] = "paused"
        state["paused_reason"] = "invalid_state_loop"
    for key in ("no_progress_streak", "recovery_attempts", "error_retry_count", "infra_retry_count"):
        if not isinstance(state.get(key), int) or isinstance(state.get(key), bool) or state[key] < 0:
            state[key] = 0
    for key in ("seen_outcomes", "decisions"):
        if not isinstance(state.get(key), list):
            state[key] = []
    if not isinstance(state.get("dispatched_keys"), dict):
        state["dispatched_keys"] = {}
    return state


def _safe_int(value: Any, default: int = 0) -> int:
    try:
        if isinstance(value, bool):
            return default
        return int(value)
    except Exception:
        return default


def _short_hash(*parts: Any) -> str:
    return hashlib.sha256("|".join(str(p) for p in parts).encode("utf-8")).hexdigest()[:16]


def _relay_key(run_id: Any, outcome_id: Any, recovery_id: Any) -> str:
    """Idempotent relay key bound to the exact (run, outcome, recovery) tuple."""
    return "relay:" + _short_hash(run_id, outcome_id, recovery_id)


def _claim_relay_key(
    state: dict[str, Any],
    run_id: str,
    outcome_id: str,
    recovery_id: str,
    now: int,
    **extra: Any,
) -> str:
    key = _relay_key(run_id, outcome_id, recovery_id)
    entry = {
        "run_id": run_id,
        "outcome_id": outcome_id,
        "recovery_id": recovery_id,
        "state": "claimed",
        "created_at": now,
    }
    entry.update(extra)
    state["dispatched_keys"].setdefault(key, entry)
    return key


def _make_decision(
    *,
    action: str,
    reason: str,
    now: int,
    outcome: dict[str, Any] | None = None,
    state: dict[str, Any] | None = None,
    recovery_id: str = "",
    relay_key: str = "",
    extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    outcome = outcome or {}
    state = state or {}
    decision_id = "dec_" + _short_hash(
        outcome.get("run_id", ""),
        outcome.get("outcome_id", ""),
        action,
        recovery_id,
        reason,
        now,
    )
    allow = action in RELAYABLE_ACTIONS
    out: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION,
        "decision_id": decision_id,
        "run_id": str(outcome.get("run_id") or ""),
        "outcome_id": str(outcome.get("outcome_id") or ""),
        "terminal": str(outcome.get("terminal") or ""),
        "action": action,
        "actionable": action in RELAYABLE_ACTIONS,
        "controller_allow_relay": "true" if allow else "false",
        "allow_relay": "true" if allow else "false",
        "pause_loop": "true" if action == "pause" else "false",
        "reason": reason,
        "recovery_id": recovery_id,
        "recovery_kind": str((state.get("recovery") or {}).get("kind") or ""),
        "recovery_state": str((state.get("recovery") or {}).get("state") or ""),
        "recovery_attempts": str(_safe_int(state.get("recovery_attempts"), 0)),
        "no_progress_streak": str(_safe_int(state.get("no_progress_streak"), 0)),
        "infra_retry_count": str(_safe_int(state.get("infra_retry_count"), 0)),
        "relay_key": relay_key,
        "duplicate_suppressed": "false",
        "retry_at": "0",
    }
    if extra:
        for key, value in extra.items():
            out[key] = "true" if value is True else ("false" if value is False else str(value))
    return out


def _load_store(args: argparse.Namespace) -> Any:
    if getattr(args, "state_file", "") or os.environ.get("CI_CONTROL_STATE_FILE"):
        return FileStateStore(args.state_file or os.environ["CI_CONTROL_STATE_FILE"])
    repo = (
        getattr(args, "state_repo", "")
        or os.environ.get("CI_CONTROL_STATE_REPO", "")
        or os.environ.get("SESSIONS_REPO", "")
        or "Hi0721yep/ocs"
    )
    branch = getattr(args, "state_branch", "") or os.environ.get("CI_CONTROL_STATE_BRANCH", "ci-control-state")
    path = getattr(args, "state_path", "") or os.environ.get(
        "CI_CONTROL_STATE_PATH", ".opencode-ci/loop/state.json"
    )
    token = os.environ.get("GH_TOKEN", "") or os.environ.get("GITHUB_TOKEN", "")
    api_base = getattr(args, "api_base", "") or os.environ.get("CI_CONTROL_API_BASE", "https://api.github.com")
    return GitHubContentsStore(repo, token, branch=branch, path=path, api_base=api_base)


def _mutate(
    store: Any,
    now: int,
    fn: Callable[[dict[str, Any]], dict[str, Any]],
    retries: int = 4,
) -> tuple[dict[str, Any], dict[str, Any]]:
    """Run fn under optimistic CAS. fn mutates a copy and returns decision/result."""
    last_exc: Exception | None = None
    for _ in range(retries):
        state, token = store.load()
        state = _normalize_state(copy.deepcopy(state), now)
        result = fn(state)
        state["updated_at"] = now
        try:
            store.save(token, state)
            return state, result
        except StateConflict as exc:
            last_exc = exc
            continue
    raise StateConflict(str(last_exc or "state CAS retries exhausted"))


def _trim_state(state: dict[str, Any]) -> None:
    seen = state.get("seen_outcomes")
    if isinstance(seen, list):
        state["seen_outcomes"] = seen[-128:]
    decisions = state.get("decisions")
    if isinstance(decisions, list):
        state["decisions"] = decisions[-64:]
    dk = state.get("dispatched_keys")
    if isinstance(dk, dict) and len(dk) > 128:
        items = sorted(dk.items(), key=lambda kv: _safe_int((kv[1] or {}).get("created_at"), 0))
        state["dispatched_keys"] = dict(items[-128:])


def _read_rollover_result(path: str) -> dict[str, Any] | None:
    if not path:
        return None
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception:
        return None
    if not isinstance(data, dict):
        return None
    if data.get("schema_version") != 1 or data.get("present") is not True:
        return None
    return data


def _lane_request_actionable(lane: int, lane_dir: str, upstream: str) -> tuple[bool, str, dict[str, Any]]:
    if lane <= 0 or not lane_dir:
        return False, "", {}
    p = Path(lane_dir) / f"lane-{lane}.json"
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
    except Exception:
        return False, "", {}
    if not isinstance(data, dict) or data.get("mode") != "rotate":
        return False, "", {}
    frm = str(data.get("from") or "").strip()
    if not frm:
        return False, "", {}
    if upstream and frm != upstream:
        return False, "", {}
    return True, "lane-rotation-requested", data


def resolve_actionable(
    outcome: dict[str, Any],
    *,
    rollover_result_file: str = "",
    lane_request_dir: str = "",
    actionable_kind: str = "",
    actionable_sid: str = "",
    actionable_route_upstream: str = "",
) -> dict[str, Any]:
    """Resolve the single executable recovery action for a quota outcome."""
    if actionable_kind:
        kind = actionable_kind
        if kind not in ("rollover_session", "rotate_lane", "rotate_canonical"):
            return {"actionable": False, "kind": "", "reason": "invalid-actionable-kind"}
        if kind == "rollover_session" and (not actionable_sid or not SESSION_RE.match(actionable_sid)):
            return {"actionable": False, "kind": "", "reason": "invalid-actionable-session"}
        return {
            "actionable": True,
            "kind": kind,
            "session_id": actionable_sid or str(outcome.get("session_id") or ""),
            "reason": "explicit-actionable-recovery",
            "source_run_id": str(outcome.get("run_id") or ""),
            "upstream": actionable_route_upstream or str(outcome.get("upstream") or ""),
        }

    # R4067: route-scoped recovery (runtime lane rotation first). A concrete
    # lane rotation request is executable even when the session owner is not.
    provider = str(outcome.get("provider") or "")
    lane = _safe_int(outcome.get("lane"), 0)
    if is_alias_provider(provider) and lane > 0:
        ok, why, req = _lane_request_actionable(lane, lane_request_dir, str(outcome.get("upstream") or ""))
        if ok:
            req_up = str(req.get("from") or "").strip()
            return {
                "actionable": True,
                "kind": "rotate_lane",
                "session_id": str(outcome.get("session_id") or ""),
                "reason": why,
                "source_run_id": str(outcome.get("run_id") or ""),
                "upstream": str(outcome.get("upstream") or req_up),
            }

    rollover = _read_rollover_result(rollover_result_file)
    if rollover is not None:
        rrun = str(rollover.get("run_id") or "")
        orun = str(outcome.get("run_id") or "")
        if rrun and orun and rrun != orun:
            rollover = None
    if rollover is not None:
        sid = str(rollover.get("chosen_sid") or "")
        actionable = rollover.get("chosen_actionable") is True
        waiting = rollover.get("waiting") is True
        candidates = _safe_int(rollover.get("candidates"), 0)
        if actionable and SESSION_RE.match(sid):
            return {
                "actionable": True,
                "kind": "rollover_session",
                "session_id": sid,
                "reason": "actionable-rollover",
                "source_run_id": str(outcome.get("run_id") or ""),
                "upstream": str(outcome.get("upstream") or ""),
            }
        if waiting:
            return {
                "actionable": False,
                "kind": "",
                "reason": "owner-not-actionable",
                "owner_state": str(rollover.get("chosen_reason") or "stopped/halted/offline"),
                "candidates": candidates,
            }
        if candidates > 0:
            # Example: a lone canonical session's first 429 only rotates the
            # canonical route (R2915).  That route-scoped action is explicit
            # and executable; an alias lane without a pending lane request has
            # no executable recovery here and must pause.
            if not is_alias_provider(provider):
                return {
                    "actionable": True,
                    "kind": "rotate_canonical",
                    "session_id": str(outcome.get("session_id") or ""),
                    "reason": "canonical-route-rotation",
                    "source_run_id": str(outcome.get("run_id") or ""),
                    "upstream": str(outcome.get("upstream") or ""),
                }
            return {
                "actionable": False,
                "kind": "",
                "reason": str(rollover.get("reason") or "no-actionable-rollover"),
                "candidates": candidates,
            }
        # candidates == 0: fall through to route-scoped rotation only.

    if not is_alias_provider(provider):
        return {
            "actionable": True,
            "kind": "rotate_canonical",
            "session_id": str(outcome.get("session_id") or ""),
            "reason": "canonical-route-rotation",
            "source_run_id": str(outcome.get("run_id") or ""),
            "upstream": str(outcome.get("upstream") or ""),
        }
    return {"actionable": False, "kind": "", "reason": "no-actionable-recovery"}


def _recovery_target(outcome: dict[str, Any], act: dict[str, Any], kind: str) -> dict[str, Any]:
    sid = str(act.get("session_id") or outcome.get("session_id") or "")
    return {
        "session_id": sid,
        "route_lease_id": str(outcome.get("route_lease_id") or ""),
        "provider": str(outcome.get("provider") or ""),
        "lane": _safe_int(outcome.get("lane"), 0),
        "scope": "session" if kind == "rollover_session" else ("lane" if kind == "rotate_lane" else "canonical"),
        "upstream": str(act.get("upstream") or outcome.get("upstream") or ""),
        "exit_ip": str(outcome.get("exit_ip") or ""),
        "source_run_id": str(outcome.get("run_id") or ""),
        "outcome_id": str(outcome.get("outcome_id") or ""),
    }


def _same_target(rec: dict[str, Any] | None, kind: str, target: dict[str, Any]) -> bool:
    if not isinstance(rec, dict):
        return False
    if rec.get("kind") != kind:
        return False
    old = rec.get("target") or {}
    if not isinstance(old, dict):
        return False
    if kind == "rollover_session":
        return old.get("session_id") == target.get("session_id")
    return (
        old.get("route_lease_id") == target.get("route_lease_id")
        and old.get("lane") == target.get("lane")
        and old.get("provider") == target.get("provider")
    )


def _new_recovery_id(outcome: dict[str, Any], kind: str, target: dict[str, Any]) -> str:
    return "rec_" + _short_hash(
        kind,
        target.get("session_id", ""),
        target.get("route_lease_id", ""),
        target.get("lane", ""),
        outcome.get("outcome_id", ""),
    )


def _pause_state(state: dict[str, Any], reason: str, now: int) -> None:
    state["loop"] = "paused"
    state["paused_reason"] = reason
    state["paused_at"] = now


def _public_reason_for_pause(outcome: dict[str, Any], why: str, state: dict[str, Any]) -> str:
    sid = str(outcome.get("session_id") or "")
    sid_red = sid[:8] + "…" if SESSION_RE.match(sid) else sid
    if why == "owner-not-actionable":
        return (
            f"quota_free_limit: owner-not-actionable for session={sid_red} "
            f"(Bot stopped/halted/offline); route_lease={outcome.get('route_lease_id', '?')}; "
            "restore the Bot or use /start after fixing the owner; no relay"
        )
    if why == "recovery_ttl_expired":
        rec = state.get("recovery") or {}
        return (
            f"quota_free_limit: recovery intent {rec.get('id', '?')} expired before ack "
            f"(ttl={rec.get('ttl_seconds', '?')}s, attempts={rec.get('attempts', 0)}/"
            f"{rec.get('max_attempts', '?')}) for session={sid_red}; inspect owner/route and manually /start"
        )
    if why == "recovery_attempts_exhausted":
        rec = state.get("recovery") or {}
        return (
            f"quota_free_limit: recovery attempts exhausted ({rec.get('attempts', 0)}/"
            f"{rec.get('max_attempts', '?')}) for session={sid_red}; manual fix required"
        )
    if why == "no_progress_limit":
        return (
            f"quota_free_limit: no_progress_streak reached {state.get('no_progress_streak', 0)} "
            f"for session={sid_red}; repeated quota endings without progress; no relay"
        )
    return f"quota_free_limit: no executable recovery action for session={sid_red} ({why}); no relay"


def _record_decision(state: dict[str, Any], dec: dict[str, Any], outcome: dict[str, Any]) -> None:
    oid = str(outcome["outcome_id"])
    state["seen_outcomes"] = [x for x in state.get("seen_outcomes", []) if x != oid] + [oid]
    state["decisions"] = [d for d in state.get("decisions", []) if isinstance(d, dict) and d.get("outcome_id") != oid]
    state["decisions"].append(copy.deepcopy(dec))
    state["last_outcome"] = {
        "outcome_id": oid,
        "run_id": str(outcome["run_id"]),
        "terminal": str(outcome["terminal"]),
        "success": bool(outcome.get("success")),
        "scope": str(outcome.get("scope") or ""),
        "provider": str(outcome.get("provider") or ""),
        "lane": _safe_int(outcome.get("lane"), 0),
        "session_id": str(outcome.get("session_id") or ""),
        "route_lease_id": str(outcome.get("route_lease_id") or ""),
        "had_healthy_turn": bool(outcome.get("had_healthy_turn")),
        "healthy_turn_count": _safe_int(outcome.get("healthy_turn_count"), 0),
        "error_streak": _safe_int(outcome.get("error_streak"), 0),
        "error_code": str(outcome.get("error_code") or ""),
        "ended_at": str(outcome.get("ended_at") or ""),
    }
    state["active_run"] = None
    _trim_state(state)


def decide(
    store: Any,
    outcome: dict[str, Any],
    now: int,
    *,
    rollover_result_file: str = "",
    lane_request_dir: str = "",
    actionable_kind: str = "",
    actionable_sid: str = "",
    actionable_upstream: str = "",
    cancelled_successor: str = "",
    prestart_hold: bool = False,
) -> dict[str, Any]:
    if prestart_hold:
        return _make_decision(
            action="hold",
            reason="prestart-window-or-budget-hold",
            now=now,
            outcome=outcome,
            extra={"prestart_hold": "true"},
        )

    ttl = _env_int("CI_RECOVERY_TTL_SECONDS", DEFAULT_TTL)
    max_attempts = _env_int("CI_RECOVERY_MAX_ATTEMPTS", DEFAULT_MAX_ATTEMPTS)
    no_progress_max = _env_int("CI_NO_PROGRESS_MAX", DEFAULT_NO_PROGRESS_MAX)
    infra_max = _env_int("CI_INFRA_RETRY_MAX", DEFAULT_INFRA_MAX)
    backoff_base = _env_int("CI_RETRY_BACKOFF_BASE_SECONDS", DEFAULT_BACKOFF_BASE)

    def _apply(state: dict[str, Any]) -> dict[str, Any]:
        terminal = str(outcome["terminal"])
        oid = str(outcome["outcome_id"])
        run_id = str(outcome["run_id"])
        for prev in state["decisions"]:
            if isinstance(prev, dict) and prev.get("outcome_id") == oid:
                return _make_decision(
                    action="duplicate_suppressed",
                    reason="outcome_already_decided",
                    now=now,
                    outcome=outcome,
                    state=state,
                    recovery_id=str(prev.get("recovery_id") or ""),
                    relay_key=str(prev.get("relay_key") or ""),
                    extra={
                        "duplicate_suppressed": True,
                        "previous_action": str(prev.get("action") or ""),
                        "previous_decision_id": str(prev.get("decision_id") or ""),
                    },
                )
        if oid in state.get("seen_outcomes", []):
            # The decision log is trimmed; seen_outcomes still proves this
            # outcome was decided earlier. Never re-authorize a relay.
            return _make_decision(
                action="duplicate_suppressed",
                reason="outcome_already_seen",
                now=now,
                outcome=outcome,
                state=state,
                extra={"duplicate_suppressed": True, "previous_action": "trimmed"},
            )

        # A controller pause is authoritative until an explicit manual/user
        # resume clears it. No later outcome may implicitly revive the loop.
        if state.get("loop") == "paused":
            dec = _make_decision(
                action="pause",
                reason="loop_paused",
                now=now,
                outcome=outcome,
                state=state,
                extra={"paused_reason": str(state.get("paused_reason") or "paused")},
            )
            return dec

        rec = state.get("recovery")
        if isinstance(rec, dict) and rec.get("state") in ("pending", "acknowledged"):
            expires = _safe_int(rec.get("expires_at"), 0)
            if expires > 0 and now >= expires:
                rec["state"] = "expired"
                rec["expired_at"] = now
                rec["expired_reason"] = "ttl_expired"
                if terminal != "healthy":
                    state["recovery_attempts"] = _safe_int(rec.get("attempts"), 0)
                    if terminal == "quota_free_limit":
                        state["no_progress_streak"] = _safe_int(state.get("no_progress_streak"), 0) + 1
                    reason = _public_reason_for_pause(outcome, "recovery_ttl_expired", state)
                    _pause_state(state, reason, now)
                    dec = _make_decision(
                        action="pause", reason="recovery_ttl_expired", now=now,
                        outcome=outcome, state=state, recovery_id=str(rec.get("id") or ""),
                    )
                    _record_decision(state, dec, outcome)
                    return dec

        if terminal == "healthy":
            health_rid = (
                str(rec.get("id") or "")
                if isinstance(rec, dict) and rec.get("state") in ("pending", "acknowledged")
                else ""
            )
            if isinstance(rec, dict) and rec.get("state") not in ("consumed", "expired"):
                rec["state"] = "consumed"
                rec["consumed_at"] = now
                rec["ack_run_id"] = run_id
            state["recovery_attempts"] = 0
            state["no_progress_streak"] = 0
            state["error_retry_count"] = 0
            state["infra_retry_count"] = 0
            state["backoff_until"] = 0
            state["loop"] = "running"
            state["paused_reason"] = None
            state["paused_at"] = 0
            health_key = _claim_relay_key(state, run_id, oid, health_rid, now)
            dec = _make_decision(
                action="relay", reason="healthy_completion", now=now, outcome=outcome, state=state,
                recovery_id=health_rid, relay_key=health_key,
            )
            _record_decision(state, dec, outcome)
            return dec

        if terminal == "quota_free_limit":
            streak = _safe_int(state.get("no_progress_streak"), 0) + 1
            state["no_progress_streak"] = streak
            state["backoff_until"] = 0
            act = resolve_actionable(
                outcome,
                rollover_result_file=rollover_result_file,
                lane_request_dir=lane_request_dir,
                actionable_kind=actionable_kind,
                actionable_sid=actionable_sid,
                actionable_route_upstream=actionable_upstream,
            )
            if not act.get("actionable"):
                why = str(act.get("reason") or "no-actionable-recovery")
                if isinstance(rec, dict) and rec.get("state") in ("pending", "acknowledged"):
                    rec["state"] = "expired"
                    rec["expired_at"] = now
                    rec["expired_reason"] = why
                reason = _public_reason_for_pause(outcome, why, state)
                _pause_state(state, reason, now)
                dec = _make_decision(
                    action="pause", reason=why, now=now, outcome=outcome, state=state,
                    recovery_id=str((rec or {}).get("id") or ""),
                    extra={"owner_state": str(act.get("owner_state") or ""),
                           "candidates": _safe_int(act.get("candidates"), 0)},
                )
                _record_decision(state, dec, outcome)
                return dec

            kind = str(act["kind"])
            target = _recovery_target(outcome, act, kind)
            existing = rec if _same_target(rec, kind, target) else None
            if existing is None and isinstance(rec, dict) and rec.get("state") not in ("consumed", "expired"):
                rec["state"] = "expired"
                rec["expired_at"] = now
                rec["expired_reason"] = "superseded"
            attempts = _safe_int((existing or {}).get("attempts"), 0)
            rid = str((existing or {}).get("id") or _new_recovery_id(outcome, kind, target))

            if existing is not None and attempts >= max_attempts:
                existing["state"] = "expired"
                existing["expired_at"] = now
                existing["expired_reason"] = "attempts_exhausted"
                state["recovery_attempts"] = attempts
                reason = (
                    f"quota_free_limit: recovery attempts exhausted ({attempts}/{max_attempts}) "
                    f"for session={str(outcome.get('session_id') or '')[:8]}…; manual fix required"
                )
                _pause_state(state, reason, now)
                dec = _make_decision(
                    action="pause", reason="recovery_attempts_exhausted", now=now,
                    outcome=outcome, state=state, recovery_id=rid,
                )
                _record_decision(state, dec, outcome)
                return dec

            if streak >= no_progress_max:
                if isinstance(rec, dict) and rec.get("state") not in ("consumed", "expired"):
                    rec["state"] = "expired"
                    rec["expired_at"] = now
                    rec["expired_reason"] = "no_progress_limit"
                reason = _public_reason_for_pause(outcome, "no_progress_limit", state)
                _pause_state(state, reason, now)
                dec = _make_decision(
                    action="pause", reason="no_progress_limit", now=now, outcome=outcome,
                    state=state, recovery_id=rid,
                )
                _record_decision(state, dec, outcome)
                return dec

            recovery = {
                "id": rid,
                "kind": kind,
                "scope": target["scope"],
                "target": target,
                "state": "pending",
                "attempts": attempts,
                "max_attempts": max_attempts,
                "ttl_seconds": ttl,
                "created_at": _safe_int((existing or {}).get("created_at"), now),
                "updated_at": now,
                "expires_at": now + ttl,
                "ack_run_id": None,
                "ack_at": 0,
                "materialized_at": _safe_int((existing or {}).get("materialized_at"), 0),
                "source_run_id": run_id,
                "outcome_id": oid,
                "failure_reason": str(act.get("reason") or ""),
            }
            state["recovery"] = recovery
            state["recovery_attempts"] = attempts
            state["loop"] = "recovering"
            state["paused_reason"] = None
            state["paused_at"] = 0
            key = _claim_relay_key(state, run_id, oid, rid, now)
            dec = _make_decision(
                action="recover",
                reason=f"quota_actionable_recovery:{kind}",
                now=now,
                outcome=outcome,
                state=state,
                recovery_id=rid,
                relay_key=key,
                extra={
                    "recovery_kind": kind,
                    "recovery_target_session": str(target.get("session_id") or "")[:8] + "…",
                    "recovery_expires_at": recovery["expires_at"],
                    "actionable_reason": str(act.get("reason") or ""),
                },
            )
            _record_decision(state, dec, outcome)
            return dec

        if terminal in ("rate_limit", "transport_error", "internal_error"):
            # Budget timeout is an intentional round boundary: relay without
            # charging any failure/recovery counters and without clearing an
            # active quota recovery or no_progress streak.
            if terminal == "internal_error" and outcome.get("error_code") == "budget_timeout":
                bt_rid = (
                    str(rec.get("id") or "")
                    if isinstance(rec, dict) and rec.get("state") in ("pending", "acknowledged")
                    else ""
                )
                key = _claim_relay_key(state, run_id, oid, bt_rid, now)
                dec = _make_decision(
                    action="relay", reason="budget_timeout_round_boundary", now=now,
                    outcome=outcome, state=state, recovery_id=bt_rid, relay_key=key,
                    extra={"retry_at": now, "retry_delay": 0},
                )
                _record_decision(state, dec, outcome)
                return dec
            attempts = _safe_int(state.get("error_retry_count"), 0) + 1
            state["error_retry_count"] = attempts
            if attempts >= max_attempts:
                _pause_state(state, f"{terminal}: retry attempts exhausted ({max_attempts})", now)
                dec = _make_decision(
                    action="pause", reason=f"{terminal}_attempts_exhausted", now=now,
                    outcome=outcome, state=state,
                )
                _record_decision(state, dec, outcome)
                return dec
            delay = min(backoff_base * (2 ** (attempts - 1)), 600)
            state["backoff_until"] = now + delay
            state["loop"] = "running"
            state["paused_reason"] = None
            retry_rid = (
                str(rec.get("id") or "")
                if isinstance(rec, dict) and rec.get("state") in ("pending", "acknowledged")
                else ""
            )
            key = _claim_relay_key(state, run_id, oid, retry_rid, now, attempts=attempts)
            dec = _make_decision(
                action="retry", reason=f"{terminal}_bounded_retry_{attempts}_of_{max_attempts}",
                now=now, outcome=outcome, state=state, recovery_id=retry_rid, relay_key=key,
                extra={"retry_at": now + delay, "retry_delay": delay, "error_retry_count": attempts},
            )
            _record_decision(state, dec, outcome)
            return dec

        if terminal == "auth_error":
            _pause_state(state, f"auth_error requires operator action (provider={outcome.get('provider', '?')})", now)
            dec = _make_decision(action="pause", reason="auth_error_requires_operator", now=now, outcome=outcome, state=state)
            _record_decision(state, dec, outcome)
            return dec

        if terminal == "aborted":
            if cancelled_successor:
                dec = _make_decision(
                    action="handoff", reason="cancelled_successor_present", now=now,
                    outcome=outcome, state=state,
                    extra={"cancelled_successor": cancelled_successor},
                )
                _record_decision(state, dec, outcome)
                return dec
            _pause_state(state, "run cancelled by operator; manual resume required", now)
            dec = _make_decision(action="pause", reason="aborted_by_operator", now=now, outcome=outcome, state=state)
            _record_decision(state, dec, outcome)
            return dec

        if terminal == "infra_error":
            # Must not alter quota/no-progress counters or an active recovery.
            n = _safe_int(state.get("infra_retry_count"), 0) + 1
            state["infra_retry_count"] = n
            if n >= infra_max:
                _pause_state(state, f"infrastructure error retry exhausted ({infra_max})", now)
                dec = _make_decision(
                    action="pause", reason="infra_retry_exhausted", now=now,
                    outcome=outcome, state=state,
                )
                _record_decision(state, dec, outcome)
                return dec
            delay = min(backoff_base * (2 ** (n - 1)), 600)
            state["backoff_until"] = now + delay
            if state.get("loop") != "paused":
                state["loop"] = "running"
            infra_rid = (
                str(rec.get("id") or "")
                if isinstance(rec, dict) and rec.get("state") in ("pending", "acknowledged")
                else ""
            )
            key = _claim_relay_key(state, run_id, oid, infra_rid, now, infra_retry=n)
            dec = _make_decision(
                action="retry_infra", reason=f"infra_error_bounded_retry_{n}_of_{infra_max}",
                now=now, outcome=outcome, state=state,
                recovery_id=infra_rid,
                relay_key=key,
                extra={"retry_at": now + delay, "retry_delay": delay},
            )
            _record_decision(state, dec, outcome)
            return dec

        _pause_state(state, f"unhandled terminal: {terminal}", now)
        dec = _make_decision(action="pause", reason="unhandled_terminal", now=now, outcome=outcome, state=state)
        _record_decision(state, dec, outcome)
        return dec

    state, result = _mutate(store, now, _apply)
    # Refresh counters/ids from the committed state for stable output.
    result["no_progress_streak"] = str(_safe_int(state.get("no_progress_streak"), 0))
    result["recovery_attempts"] = str(_safe_int(state.get("recovery_attempts"), 0))
    rec = state.get("recovery") if isinstance(state.get("recovery"), dict) else None
    result["recovery_id"] = str((rec or {}).get("id") or result.get("recovery_id") or "")
    result["recovery_state"] = str((rec or {}).get("state") or result.get("recovery_state") or "")
    result["recovery_kind"] = str((rec or {}).get("kind") or result.get("recovery_kind") or "")
    return result


def _remove_materialized(home: Path, rec: dict[str, Any] | None) -> None:
    if not isinstance(rec, dict):
        return
    rid = str(rec.get("id") or "")
    target = rec.get("target") or {}
    if not isinstance(target, dict):
        return
    cfg = home / ".config" / "opencode"
    candidates: list[Path] = []
    sid = str(target.get("session_id") or "")
    if rec.get("kind") == "rollover_session" and sid and SESSION_RE.match(sid):
        candidates.append(cfg / "rollover-requests" / f"{sid}.json")
    if rec.get("kind") == "rotate_lane":
        lane = _safe_int(target.get("lane"), 0)
        if lane > 0:
            candidates.append(cfg / "exit-lane-requests" / f"lane-{lane}.json")
    if rid:
        candidates.append(cfg / "loop-recovery" / f"{rid}.json")
    for p in candidates:
        try:
            if not p.is_file():
                continue
            data = json.loads(p.read_text(encoding="utf-8"))
            if isinstance(data, dict) and str(data.get("controller_recovery_id") or "") == rid:
                p.unlink()
        except Exception:
            pass


def _cleanup_stale_controller_requests(home: Path, active_id: str) -> None:
    """Remove stale request files; the durable controller is the sole authority.

    At run prepare (before OpenCode/bridge boot) any request file that does not
    belong to the currently acknowledged recovery intent is stale, including
    legacy files written by older snapshots without a controller id.  The
    active intent is materialized right after this cleanup.
    """
    cfg = home / ".config" / "opencode"
    for pattern in ("rollover-requests/*.json", "exit-lane-requests/lane-*.json", "loop-recovery/*.json"):
        for p in cfg.glob(pattern):
            try:
                data = json.loads(p.read_text(encoding="utf-8"))
            except Exception:
                data = None
            rid = ""
            if isinstance(data, dict):
                rid = str(data.get("controller_recovery_id") or "")
                if not rid and p.parent.name == "loop-recovery":
                    rid = str(data.get("recovery_id") or "")
            if not active_id or rid != active_id:
                try:
                    p.unlink()
                except Exception:
                    pass


def materialize_recovery(rec: dict[str, Any], home: Path, ack_run_id: str, now: int, egress_dir: str = "") -> list[str]:
    """Write the durable intent into legacy HOME/runner channels for the bridge."""
    rid = str(rec.get("id") or "")
    kind = str(rec.get("kind") or "")
    target = rec.get("target") or {}
    if not isinstance(target, dict):
        raise StateStoreError("recovery_invalid_target", "recovery target missing")
    cfg = home / ".config" / "opencode"
    written: list[str] = []
    now_ms = int(now) * 1000
    mirror = cfg / "loop-recovery" / f"{rid}.json"
    try:
        write_json_atomic(
            mirror,
            {
                "schema_version": SCHEMA_VERSION,
                "recovery_id": rid,
                "kind": kind,
                "scope": target.get("scope"),
                "target": target,
                "ack_run_id": ack_run_id,
                "materialized_at": now,
            },
        )
        written.append(str(mirror))
    except Exception as exc:
        raise StateStoreError("materialize_failed", f"cannot write recovery mirror: {exc}") from exc

    if kind == "rollover_session":
        sid = str(target.get("session_id") or "")
        if not SESSION_RE.match(sid):
            raise StateStoreError("recovery_invalid_target", "rollover recovery has invalid session id")
        path = cfg / "rollover-requests" / f"{sid}.json"
        try:
            write_json_atomic(
                path,
                {
                    "sid": sid,
                    "ts": now_ms,
                    "first429At": _safe_int(target.get("first429_at"), now_ms),
                    "reason": "controller-recovery",
                    "run": str(target.get("source_run_id") or ack_run_id),
                    "userInitiated": False,
                    "continuation": True,
                    "controller_recovery_id": rid,
                    "route_lease_id": str(target.get("route_lease_id") or ""),
                    "provider": str(target.get("provider") or ""),
                    "lane": _safe_int(target.get("lane"), 0),
                },
            )
            written.append(str(path))
        except Exception as exc:
            raise StateStoreError("materialize_failed", f"cannot write rollover request: {exc}") from exc
        lane = _safe_int(target.get("lane"), 0)
        up = str(target.get("upstream") or "")
        if lane > 0 and up:
            lpath = cfg / "exit-lane-requests" / f"lane-{lane}.json"
            try:
                write_json_atomic(
                    lpath,
                    {
                        "v": 1,
                        "mode": "rotate",
                        "lane": lane,
                        "provider": str(target.get("provider") or f"opencode-x{lane}"),
                        "from": up,
                        "sid": sid,
                        "at": now_ms,
                        "controller_recovery_id": rid,
                    },
                )
                written.append(str(lpath))
            except Exception as exc:
                raise StateStoreError("materialize_failed", f"cannot write lane rotation request: {exc}") from exc
    elif kind == "rotate_lane":
        lane = _safe_int(target.get("lane"), 0)
        up = str(target.get("upstream") or "")
        if lane <= 0 or not up:
            raise StateStoreError("recovery_invalid_target", "rotate_lane recovery requires lane and upstream")
        path = cfg / "exit-lane-requests" / f"lane-{lane}.json"
        try:
            write_json_atomic(
                path,
                {
                    "v": 1,
                    "mode": "rotate",
                    "lane": lane,
                    "provider": str(target.get("provider") or f"opencode-x{lane}"),
                    "from": up,
                    "sid": str(target.get("session_id") or ""),
                    "at": now_ms,
                    "controller_recovery_id": rid,
                },
            )
            written.append(str(path))
        except Exception as exc:
            raise StateStoreError("materialize_failed", f"cannot write lane rotation request: {exc}") from exc
    elif kind == "rotate_canonical":
        # Canonical route rotation is executed by the next run's egress
        # selection (the previous canonical exit was isolated/blacklisted).
        # Do not write egress-dir/hot-switch.request here: that file triggers
        # an extra in-run switch after the next OpenCode process exits. The
        # durable mirror above is the materialized ack artifact.
        _ = egress_dir
    else:
        raise StateStoreError("recovery_invalid_kind", f"unsupported recovery kind: {kind}")
    return written


def prepare(
    store: Any,
    run_id: str,
    now: int,
    *,
    home: str,
    egress_dir: str = "",
    lease_seconds: int = 1800,
) -> dict[str, Any]:
    home_path = Path(home or "/root")

    def _apply(state: dict[str, Any]) -> dict[str, Any]:
        rec = state.get("recovery")
        active_id = ""
        if isinstance(rec, dict) and rec.get("state") in ("pending", "acknowledged"):
            active_id = str(rec.get("id") or "")
        _cleanup_stale_controller_requests(home_path, active_id)
        if state.get("loop") == "paused":
            return {
                "prepared": False,
                "loop": "paused",
                "paused_reason": str(state.get("paused_reason") or "loop_paused"),
                "recovery_id": str((state.get("recovery") or {}).get("id") or ""),
                "recovery_state": str((state.get("recovery") or {}).get("state") or ""),
            }
        out: dict[str, Any] = {
            "prepared": True,
            "loop": str(state.get("loop") or "running"),
            "recovery_id": "",
            "recovery_kind": "",
            "recovery_state": "",
            "recovery_ack_run_id": "",
            "recovery_attempts": str(_safe_int(state.get("recovery_attempts"), 0)),
            "no_progress_streak": str(_safe_int(state.get("no_progress_streak"), 0)),
            "materialized": "false",
            "expired": "false",
        }
        if isinstance(rec, dict) and rec.get("state") in ("pending", "acknowledged"):
            rid = str(rec.get("id") or "")
            expires = _safe_int(rec.get("expires_at"), 0)
            attempts = _safe_int(rec.get("attempts"), 0)
            max_attempts = _safe_int(rec.get("max_attempts"), DEFAULT_MAX_ATTEMPTS)
            if expires > 0 and now >= expires:
                rec["state"] = "expired"
                rec["expired_at"] = now
                rec["expired_reason"] = "ttl_expired"
                state["recovery_attempts"] = attempts
                reason = (
                    f"quota_free_limit: recovery intent {rid} expired before ack "
                    f"(ttl={rec.get('ttl_seconds', '?')}s, attempts={attempts}/{max_attempts}); "
                    "inspect owner/route and manually /start"
                )
                _pause_state(state, reason, now)
                _cleanup_stale_controller_requests(home_path, "")
                out.update({"prepared": False, "expired": "true", "loop": "paused",
                            "paused_reason": reason, "recovery_id": rid,
                            "recovery_kind": str(rec.get("kind") or ""),
                            "recovery_state": "expired"})
                return out
            if attempts >= max_attempts:
                rec["state"] = "expired"
                rec["expired_at"] = now
                rec["expired_reason"] = "attempts_exhausted"
                state["recovery_attempts"] = attempts
                reason = (
                    f"quota_free_limit: recovery attempts exhausted ({attempts}/{max_attempts}) "
                    f"for intent {rid}; manual fix required"
                )
                _pause_state(state, reason, now)
                _cleanup_stale_controller_requests(home_path, "")
                out.update({"prepared": False, "expired": "true", "loop": "paused",
                            "paused_reason": reason, "recovery_id": rid,
                            "recovery_kind": str(rec.get("kind") or ""),
                            "recovery_state": "expired"})
                return out
            if rec.get("state") == "acknowledged" and str(rec.get("ack_run_id") or "") == run_id:
                out.update({
                    "recovery_id": rid,
                    "recovery_kind": str(rec.get("kind") or ""),
                    "recovery_state": "acknowledged",
                    "recovery_ack_run_id": run_id,
                    "recovery_attempts": str(attempts),
                    "materialized": "true",
                    "recovery_expires_at": str(rec.get("expires_at") or 0),
                })
            else:
                written = materialize_recovery(rec, home_path, run_id, now, egress_dir=egress_dir)
                attempts += 1
                rec["attempts"] = attempts
                rec["state"] = "acknowledged"
                rec["ack_run_id"] = run_id
                rec["ack_at"] = now
                rec["materialized_at"] = now
                rec["updated_at"] = now
                rec["materialized_files"] = [Path(p).name for p in written]
                state["recovery_attempts"] = attempts
                out.update({
                    "recovery_id": rid,
                    "recovery_kind": str(rec.get("kind") or ""),
                    "recovery_state": "acknowledged",
                    "recovery_ack_run_id": run_id,
                    "recovery_attempts": str(attempts),
                    "materialized": "true",
                    "recovery_expires_at": str(rec.get("expires_at") or 0),
                })
        state["active_run"] = {
            "run_id": run_id,
            "started_at": now,
            "lease_until": now + lease_seconds,
        }
        return out

    _state, result = _mutate(store, now, _apply)
    return result


def resume(store: Any, run_id: str, now: int, *, home: str = "") -> dict[str, Any]:
    home_path = Path(home or os.environ.get("HOME", "/root"))

    def _apply(state: dict[str, Any]) -> dict[str, Any]:
        rec = state.get("recovery")
        cleared = False
        if isinstance(rec, dict) and rec.get("state") not in ("consumed", "expired"):
            _remove_materialized(home_path, rec)
            rec["state"] = "expired"
            rec["expired_at"] = now
            rec["expired_reason"] = "manual_resume"
            cleared = True
        state["loop"] = "running"
        state["paused_reason"] = None
        state["paused_at"] = 0
        state["no_progress_streak"] = 0
        state["recovery_attempts"] = 0
        state["error_retry_count"] = 0
        state["infra_retry_count"] = 0
        state["backoff_until"] = 0
        state["active_run"] = {"run_id": run_id, "started_at": now, "lease_until": now + 1800}
        return {
            "resumed": "true",
            "run_id": run_id,
            "cleared_recovery": "true" if cleared else "false",
        }

    _state, result = _mutate(store, now, _apply)
    return result


def confirm_relay(store: Any, key: str, status: str, now: int, *, successor_run_id: str = "") -> dict[str, Any]:
    if status not in ("dispatched", "failed"):
        raise StateStoreError("relay_status_invalid", "relay status must be dispatched or failed")

    def _apply(state: dict[str, Any]) -> dict[str, Any]:
        dk = state.get("dispatched_keys") or {}
        if not isinstance(dk, dict) or key not in dk:
            raise StateStoreError("relay_key_unknown", "relay idempotency key not found")
        entry = dk[key]
        if not isinstance(entry, dict):
            entry = {}
            dk[key] = entry
        cur = str(entry.get("state") or "")
        recorded_successor = str(entry.get("successor_run_id") or "")
        if cur == "dispatched":
            # Dispatch is terminal: a late/duplicate failed confirmation must
            # never downgrade it and re-open the same relay key.
            if status == "failed":
                return {
                    "updated": "false", "reason": "already_dispatched_no_downgrade",
                    "relay_key": key, "status": "dispatched",
                    "successor_run_id": recorded_successor,
                }
            if successor_run_id and recorded_successor and recorded_successor != successor_run_id:
                raise StateStoreError(
                    "relay_successor_conflict",
                    "relay key already confirmed with a different successor run",
                )
            if successor_run_id and not recorded_successor:
                entry["successor_run_id"] = successor_run_id
                entry["updated_at"] = now
                return {
                    "updated": "true", "reason": "successor_recorded", "relay_key": key,
                    "status": "dispatched", "successor_run_id": successor_run_id,
                }
            return {
                "updated": "false", "reason": "already_dispatched", "relay_key": key,
                "status": "dispatched", "successor_run_id": recorded_successor,
            }
        if cur == "failed" and status == "failed":
            return {
                "updated": "false", "reason": "already_failed", "relay_key": key,
                "status": "failed", "successor_run_id": recorded_successor,
            }
        entry["state"] = "dispatched" if status == "dispatched" else "failed"
        entry["updated_at"] = now
        if status == "dispatched":
            entry["dispatched_at"] = now
        else:
            entry["failed_at"] = now
        if successor_run_id:
            entry["successor_run_id"] = successor_run_id
        return {
            "updated": "true", "relay_key": key, "status": status,
            "successor_run_id": str(entry.get("successor_run_id") or ""),
        }

    _state, result = _mutate(store, now, _apply)
    return result


def status(store: Any, now: int, *, repair_expired: bool = False, watchdog: bool = False) -> dict[str, Any]:
    try:
        state, token = store.load()
    except StateStoreError as exc:
        return {
            "state_unavailable": "true",
            "error": exc.code,
            "retryable": "true" if exc.retryable else "false",
            "alert": "true",
            "dispatch_allowed": "false",
            "retry_after": now + 300,
            "reason": f"control_state_unavailable:{exc.code}",
            **({"state": "unavailable"} if watchdog else {}),
        }
    if state is None:
        state = empty_state(now)
    state = _normalize_state(copy.deepcopy(state), now)
    rec = state.get("recovery") if isinstance(state.get("recovery"), dict) else None
    expired = bool(rec and rec.get("state") in ("pending", "acknowledged")
                   and _safe_int(rec.get("expires_at"), 0) > 0
                   and now >= _safe_int(rec.get("expires_at"), 0))
    if expired and repair_expired:
        def _repair(st: dict[str, Any]) -> dict[str, Any]:
            r = st.get("recovery")
            if isinstance(r, dict) and r.get("state") in ("pending", "acknowledged") and now >= _safe_int(r.get("expires_at"), 0):
                r["state"] = "expired"
                r["expired_at"] = now
                r["expired_reason"] = "ttl_expired"
                st["recovery_attempts"] = _safe_int(r.get("attempts"), 0)
                reason = (
                    f"quota_free_limit: recovery intent {r.get('id')} expired before ack "
                    f"(ttl={r.get('ttl_seconds')}s, attempts={r.get('attempts')}/{r.get('max_attempts')}); "
                    "inspect owner/route and manually /start"
                )
                _pause_state(st, reason, now)
            return {"repaired": "true"}
        try:
            state, _ = _mutate(store, now, _repair)
            expired = False
        except StateStoreError as exc:
            return {
                "state_unavailable": "true",
                "error": exc.code,
                "retryable": "true" if exc.retryable else "false",
                "alert": "true",
                "dispatch_allowed": "false",
                "retry_after": now + 300,
                "reason": f"control_state_unavailable:{exc.code}",
            }
    rec = state.get("recovery") if isinstance(state.get("recovery"), dict) else None
    loop = str(state.get("loop") or "running")
    out: dict[str, Any] = {
        "state_unavailable": "false",
        "loop": loop,
        "no_progress_streak": str(_safe_int(state.get("no_progress_streak"), 0)),
        "recovery_attempts": str(_safe_int(state.get("recovery_attempts"), 0)),
        "error_retry_count": str(_safe_int(state.get("error_retry_count"), 0)),
        "infra_retry_count": str(_safe_int(state.get("infra_retry_count"), 0)),
        "paused_reason": str(state.get("paused_reason") or ""),
        "recovery_id": str((rec or {}).get("id") or ""),
        "recovery_kind": str((rec or {}).get("kind") or ""),
        "recovery_state": str((rec or {}).get("state") or ""),
        "recovery_attempts_used": str(_safe_int((rec or {}).get("attempts"), 0)),
        "recovery_expires_at": str(_safe_int((rec or {}).get("expires_at"), 0)),
        "expired": "true" if expired else "false",
    }
    if loop == "paused":
        out.update({"dispatch_allowed": "false", "reason": f"paused:{state.get('paused_reason') or 'unknown'}"})
    elif expired:
        out.update({"dispatch_allowed": "false", "reason": "recovery_ttl_expired"})
    elif rec and rec.get("state") in ("pending", "acknowledged"):
        out.update({"dispatch_allowed": "true", "reason": f"recovery_{rec.get('state')}"})
    else:
        out.update({"dispatch_allowed": "true", "reason": f"loop_{loop}"})
    if watchdog:
        out["state"] = "paused" if loop == "paused" else ("recovering" if loop == "recovering" else "running")
    return out


def _add_store_args(p: argparse.ArgumentParser) -> None:
    p.add_argument("--state-file", default="")
    p.add_argument("--state-repo", default="")
    p.add_argument("--state-branch", default="")
    p.add_argument("--state-path", default="")
    p.add_argument("--api-base", default="")
    p.add_argument("--now", type=int, default=0)


def _emit(result: dict[str, Any], out_file: str = "") -> None:
    if out_file:
        write_json_atomic(out_file, result)
    keys = [
        "state_unavailable", "prepared", "resumed", "updated", "decision_id", "run_id",
        "outcome_id", "terminal", "action", "actionable", "controller_allow_relay",
        "allow_relay", "pause_loop", "reason", "recovery_id", "recovery_kind",
        "recovery_state", "recovery_attempts", "no_progress_streak", "error_retry_count", "infra_retry_count",
        "relay_key", "duplicate_suppressed", "retry_at", "retry_delay", "recovery_expires_at",
        "recovery_ack_run_id", "materialized", "expired", "loop", "paused_reason",
        "owner_state", "candidates", "actionable_reason", "recovery_target_session",
        "previous_action", "previous_decision_id", "cancelled_successor", "prestart_hold",
        "cleared_recovery", "successor_run_id", "status", "dispatch_allowed", "state",
        "alert", "retryable", "retry_after", "error",
    ]
    def _emit_value(value: Any) -> str:
        if value is True:
            return "true"
        if value is False:
            return "false"
        if value is None:
            return ""
        if isinstance(value, (dict, list)):
            return json.dumps(value, ensure_ascii=False, separators=(",", ":"))
        return str(value)

    printed: set[str] = set()
    for key in keys:
        if key in result and key not in printed:
            print(f"{key}={_emit_value(result[key])}")
            printed.add(key)
    for key in sorted(result):
        if key not in printed:
            print(f"{key}={_emit_value(result[key])}")
            printed.add(key)


def _handle_store_error(exc: StateStoreError, now: int, *, action: str = "hold") -> tuple[dict[str, Any], int]:
    code = "state_conflict" if isinstance(exc, StateConflict) else exc.code
    retryable = True if isinstance(exc, StateConflict) else exc.retryable
    out = {
        "state_unavailable": "true",
        "error": code,
        "retryable": "true" if retryable else "false",
        "alert": "true",
        "action": action,
        "controller_allow_relay": "false",
        "allow_relay": "false",
        "pause_loop": "true" if action in ("pause", "hold") else "false",
        "reason": f"control_state_unavailable:{code}",
        "retry_after": now + 300,
        "dispatch_allowed": "false",
    }
    return out, 2


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="durable iterate loop controller")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_dec = sub.add_parser("decide")
    _add_store_args(p_dec)
    p_dec.add_argument("--outcome-file", required=True)
    p_dec.add_argument("--rollover-result-file", default="")
    p_dec.add_argument("--lane-request-dir", default="")
    p_dec.add_argument("--actionable-kind", default="")
    p_dec.add_argument("--actionable-sid", default="")
    p_dec.add_argument("--actionable-upstream", default="")
    p_dec.add_argument("--cancelled-successor", default="")
    p_dec.add_argument("--prestart-hold", action="store_true")
    p_dec.add_argument("--out", default="")

    p_prep = sub.add_parser("prepare")
    _add_store_args(p_prep)
    p_prep.add_argument("--run-id", required=True)
    p_prep.add_argument("--home", default="")
    p_prep.add_argument("--egress-dir", default="")
    p_prep.add_argument("--lease-seconds", type=int, default=1800)
    p_prep.add_argument("--out", default="")

    p_res = sub.add_parser("resume")
    _add_store_args(p_res)
    p_res.add_argument("--run-id", required=True)
    p_res.add_argument("--home", default="")
    p_res.add_argument("--out", default="")

    p_conf = sub.add_parser("confirm-relay")
    _add_store_args(p_conf)
    p_conf.add_argument("--key", required=True)
    p_conf.add_argument("--status", required=True, choices=["dispatched", "failed"])
    p_conf.add_argument("--successor-run-id", default="")
    p_conf.add_argument("--out", default="")

    p_stat = sub.add_parser("status")
    _add_store_args(p_stat)
    p_stat.add_argument("--watchdog", action="store_true")
    p_stat.add_argument("--repair-expired", action="store_true")
    p_stat.add_argument("--out", default="")

    args = parser.parse_args(argv)
    now = int(args.now) if getattr(args, "now", 0) else int(time.time())
    try:
        store = _load_store(args)
    except StateStoreError as exc:
        out, rc = _handle_store_error(exc, now)
        _emit(out)
        return rc

    if args.cmd == "status":
        try:
            result = status(store, now, repair_expired=args.repair_expired, watchdog=args.watchdog)
        except StateStoreError as exc:
            out, rc = _handle_store_error(exc, now)
            _emit(out)
            return rc
        _emit(result, args.out)
        return 0 if result.get("state_unavailable") != "true" else 1

    if args.cmd == "decide":
        try:
            outcome = load_outcome(args.outcome_file)
        except OutcomeError as exc:
            def _invalid(state: dict[str, Any]) -> dict[str, Any]:
                reason = f"invalid_round_outcome: {str(exc)[:180]}; loop paused (fail-closed)"
                _pause_state(state, reason, now)
                dec = _make_decision(action="pause", reason="invalid_round_outcome", now=now, state=state)
                state["decisions"].append(copy.deepcopy(dec))
                state["last_outcome"] = {"terminal": "invalid", "error": str(exc)[:180]}
                _trim_state(state)
                return dec
            try:
                _state, result = _mutate(store, now, _invalid)
            except StateStoreError as exc2:
                out, rc = _handle_store_error(exc2, now)
                _emit(out)
                return rc
            _emit(result, args.out)
            return 0
        try:
            result = decide(
                store,
                outcome,
                now,
                rollover_result_file=args.rollover_result_file,
                lane_request_dir=args.lane_request_dir,
                actionable_kind=args.actionable_kind,
                actionable_sid=args.actionable_sid,
                actionable_upstream=args.actionable_upstream,
                cancelled_successor=args.cancelled_successor,
                prestart_hold=args.prestart_hold,
            )
        except StateStoreError as exc:
            out, rc = _handle_store_error(exc, now)
            _emit(out)
            return rc
        _emit(result, args.out)
        return 0

    if args.cmd == "prepare":
        try:
            result = prepare(store, args.run_id, now, home=args.home or os.environ.get("HOME", "/root"),
                             egress_dir=args.egress_dir, lease_seconds=args.lease_seconds)
        except StateStoreError as exc:
            out, rc = _handle_store_error(exc, now)
            _emit(out)
            return rc
        _emit(result, args.out)
        return 0

    if args.cmd == "resume":
        try:
            result = resume(store, args.run_id, now, home=args.home or os.environ.get("HOME", "/root"))
        except StateStoreError as exc:
            out, rc = _handle_store_error(exc, now)
            _emit(out)
            return rc
        _emit(result, args.out)
        return 0

    if args.cmd == "confirm-relay":
        try:
            result = confirm_relay(store, args.key, args.status, now, successor_run_id=args.successor_run_id)
        except StateStoreError as exc:
            out, rc = _handle_store_error(exc, now)
            _emit(out)
            return rc
        _emit(result, args.out)
        return 0

    return 64


if __name__ == "__main__":
    sys.exit(main())
