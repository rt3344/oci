#!/usr/bin/env python3
"""Unified CI round-outcome contract (schema v1).

The workflow and the loop controller must never infer control state from log
text or truncated session ids.  Every round emits one structured outcome with
the complete session and route-lease identities.  Invalid or missing outcomes
fail closed to a pause.

This module is intentionally dependency-free (Python stdlib only) so it can run
in the Actions runner before any project toolchain is installed.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1
TERMINALS = (
    "healthy",
    "quota_free_limit",
    "rate_limit",
    "transport_error",
    "auth_error",
    "internal_error",
    "aborted",
    "infra_error",
)
SCOPES = ("canonical", "lane", "session")

SESSION_RE = re.compile(r"^ses_[A-Za-z0-9_-]{3,128}$")
LEASE_RE = re.compile(r"^lease[_-][A-Za-z0-9._:-]{4,160}$")
OUTCOME_RE = re.compile(r"^out_[A-Za-z0-9._:-]{6,160}$")
RUN_RE = re.compile(r"^[A-Za-z0-9._:-]{1,80}$")


class OutcomeError(ValueError):
    """Invalid outcome; callers must fail closed."""


def _is_int(v: Any) -> bool:
    return isinstance(v, int) and not isinstance(v, bool)


def _is_num(v: Any) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def redact_sid(sid: Any) -> str:
    s = str(sid or "")
    if SESSION_RE.match(s):
        return s[:8] + "…"
    return s


def is_alias_provider(provider: Any) -> bool:
    return bool(re.match(r"^opencode-x[0-9]+$", str(provider or "").strip()))


def scope_for_provider(provider: Any) -> str:
    return "lane" if is_alias_provider(provider) else "canonical"


def _safe_token(value: Any, fallback: str = "unknown") -> str:
    raw = str(value or "").strip().lower()
    raw = re.sub(r"[^a-z0-9._-]+", "-", raw).strip("-")
    return raw[:32] or fallback


def _stable_hash32(value: str) -> str:
    """FNV-1a 32-bit over UTF-16 code units, matching the plugin helper."""
    h = 2166136261
    raw = value.encode("utf-16-le")
    for i in range(0, len(raw), 2):
        unit = raw[i] | (raw[i + 1] << 8)
        h ^= unit
        h = (h * 16777619) & 0xFFFFFFFF
    return f"{h:08x}"


def _stable_hash64(value: str) -> str:
    return _stable_hash32(value) + _stable_hash32("salt:" + value)


def make_route_lease_id(
    scope: str,
    lane: int,
    provider: str,
    upstream: str = "",
    egress_ip: str = "",
) -> str:
    """Deterministic full route-lease identity for a route scope."""
    # Key order matches the TypeScript producer's JSON.stringify; both
    # producers therefore mint the same lease id for the same route.
    material = json.dumps(
        {
            "scope": scope,
            "lane": int(lane),
            "provider": str(provider or ""),
            "upstream": str(upstream or ""),
            "egress_ip": str(egress_ip or ""),
        },
        separators=(",", ":"),
        ensure_ascii=False,
    )
    digest = _stable_hash64(material)
    return f"lease_{_safe_token(scope, 'route')}_l{int(lane)}_{_safe_token(provider, 'route')}_{digest}"


def make_outcome_id(
    run_id: str,
    terminal: str,
    session_id: str,
    route_lease_id: str,
    ended_at: str,
    error_code: str = "",
) -> str:
    material = "|".join(
        [str(run_id), str(terminal), str(session_id), str(route_lease_id), str(ended_at), str(error_code)]
    )
    return "out_" + _stable_hash64(material)


def canonicalize_outcome(obj: dict[str, Any]) -> dict[str, Any]:
    """Return a normalized copy after validating the strict control fields."""
    if not isinstance(obj, dict):
        raise OutcomeError("outcome must be a JSON object")
    errors = validate_outcome(obj)
    if errors:
        raise OutcomeError("; ".join(errors))
    out = dict(obj)
    out["schema_version"] = SCHEMA_VERSION
    out["terminal"] = str(obj["terminal"])
    # Contract: success only means the round completed normally with a healthy
    # terminal; sticky legacy success flags or hand-edited artifacts must not
    # make a quota/error round look successful.
    out["success"] = out["terminal"] == "healthy"
    out["had_healthy_turn"] = bool(obj.get("had_healthy_turn", False))
    out["healthy_turn_count"] = int(obj.get("healthy_turn_count", 0))
    out["lane"] = int(obj.get("lane", 0))
    out["error_streak"] = int(obj.get("error_streak", 0))
    out["scope"] = str(obj.get("scope") or scope_for_provider(out.get("provider")))
    if out["scope"] not in SCOPES:
        out["scope"] = scope_for_provider(out.get("provider"))
    if not out.get("outcome_id"):
        out["outcome_id"] = make_outcome_id(
            out["run_id"],
            out["terminal"],
            out["session_id"],
            out["route_lease_id"],
            out["ended_at"],
            str(out.get("error_code") or ""),
        )
    for key in ("exit_ip", "upstream", "error_code", "source"):
        if key in out and out[key] is not None:
            out[key] = str(out[key])
    if "exit_code" in out:
        try:
            out["exit_code"] = int(out["exit_code"])
        except Exception:
            out["exit_code"] = None
    return out


def validate_outcome(obj: Any) -> list[str]:
    errors: list[str] = []
    if not isinstance(obj, dict):
        return ["outcome must be a JSON object"]
    if obj.get("schema_version") != SCHEMA_VERSION:
        errors.append(f"schema_version must be {SCHEMA_VERSION}")
    terminal = obj.get("terminal")
    if terminal not in TERMINALS:
        errors.append(f"terminal must be one of {', '.join(TERMINALS)}")
    run_id = obj.get("run_id")
    if not isinstance(run_id, str) or not RUN_RE.match(run_id):
        errors.append("run_id must be a non-empty safe identifier")
    if "success" in obj and not isinstance(obj.get("success"), bool):
        errors.append("success must be boolean when present")
    if not isinstance(obj.get("had_healthy_turn"), bool):
        errors.append("had_healthy_turn must be boolean")
    if not _is_int(obj.get("healthy_turn_count")) or obj.get("healthy_turn_count", -1) < 0:
        errors.append("healthy_turn_count must be a non-negative integer")
    sid = obj.get("session_id")
    if not isinstance(sid, str) or not SESSION_RE.match(sid):
        errors.append("session_id must be a complete ses_ identifier (never truncated)")
    lease = obj.get("route_lease_id")
    if not isinstance(lease, str) or not LEASE_RE.match(lease):
        errors.append("route_lease_id must be a complete lease identifier")
    provider = obj.get("provider")
    if not isinstance(provider, str) or not provider.strip() or len(provider) > 80:
        errors.append("provider must be a non-empty string")
    lane = obj.get("lane")
    if not _is_int(lane) or lane < 0 or lane > 99:
        errors.append("lane must be an integer in 0..99")
    if "scope" in obj and obj.get("scope") not in SCOPES:
        errors.append(f"scope must be one of {', '.join(SCOPES)}")
    if not _is_int(obj.get("error_streak")) or obj.get("error_streak", -1) < 0:
        errors.append("error_streak must be a non-negative integer")
    ended = obj.get("ended_at")
    if not isinstance(ended, str) or not ended.strip():
        errors.append("ended_at must be a non-empty timestamp")
    if "outcome_id" in obj and obj.get("outcome_id") is not None:
        oid = obj.get("outcome_id")
        if not isinstance(oid, str) or not OUTCOME_RE.match(oid):
            errors.append("outcome_id must match out_* when present")
    for key in ("exit_ip", "upstream", "error_code", "source"):
        if key in obj and obj[key] is not None and not isinstance(obj[key], str):
            errors.append(f"{key} must be a string when present")
    if "exit_code" in obj and obj["exit_code"] is not None and not _is_int(obj["exit_code"]):
        errors.append("exit_code must be an integer or null")
    return errors


def load_outcome(path: str | os.PathLike[str]) -> dict[str, Any]:
    try:
        with open(path, "r", encoding="utf-8") as fh:
            raw = json.load(fh)
    except FileNotFoundError as exc:
        raise OutcomeError(f"outcome file missing: {path}") from exc
    except Exception as exc:
        raise OutcomeError(f"outcome file unreadable: {exc}") from exc
    return canonicalize_outcome(raw)


def write_json_atomic(path: str | os.PathLike[str], obj: dict[str, Any]) -> None:
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{p.name}.", dir=str(p.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(obj, fh, ensure_ascii=False, indent=2, sort_keys=True)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, p)
    finally:
        try:
            if os.path.exists(tmp):
                os.unlink(tmp)
        except OSError:
            pass


def _read_json(path: str | os.PathLike[str]) -> dict[str, Any] | None:
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else None
    except Exception:
        return None


def _read_count(path: Path) -> int | None:
    try:
        txt = path.read_text(encoding="utf-8").strip()
        digits = re.sub(r"[^0-9]", "", txt)[:9]
        return int(digits) if digits else None
    except Exception:
        return None


def _iso_from_epoch(epoch: int) -> str:
    return datetime.fromtimestamp(int(epoch), tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _select_evidence_session(
    evidence: dict[str, Any] | None,
    *,
    run_id: str,
    provider: str,
    session_id: str,
) -> tuple[str, dict[str, Any]]:
    if not evidence:
        return "", {}
    sessions = evidence.get("sessions")
    if not isinstance(sessions, dict):
        return "", {}
    if session_id and isinstance(sessions.get(session_id), dict):
        return session_id, sessions[session_id]
    candidates: list[tuple[int, str, dict[str, Any]]] = []
    for sid, rec in sessions.items():
        if not isinstance(rec, dict) or not SESSION_RE.match(str(sid)):
            continue
        rec_provider = str(rec.get("provider") or "")
        rec_run = str(rec.get("run") or "")
        if run_id and rec_run and rec_run != run_id:
            # Evidence left over from a previous run cannot become this
            # round's outcome target; legacy evidence without a run field is
            # still tolerated for migration.
            continue
        score = 0
        if provider and rec_provider == provider:
            score += 8
        if run_id and rec_run == run_id:
            score += 4
        if provider and rec_provider and rec_provider != provider:
            continue
        last = rec.get("last429At")
        if _is_num(last):
            score_ts = int(last)
        else:
            score_ts = 0
        candidates.append((score, score_ts, sid, rec))
    if not candidates:
        return "", {}
    candidates.sort(key=lambda item: (item[0], item[1]), reverse=True)
    _, _, sid, rec = candidates[0]
    return sid, rec


def _bound_session_from_home(home: str) -> str:
    cfg = Path(home) / ".config" / "opencode"
    for path in sorted(cfg.glob("tg-chats*.json")):
        state = _read_json(path) or {}
        if state.get("sessionMode") == "unbound":
            continue
        for key in ("front", "pinned"):
            sid = state.get(key)
            if isinstance(sid, str) and SESSION_RE.match(sid):
                return sid
    return ""


def build_legacy_outcome(args: argparse.Namespace) -> dict[str, Any]:
    """Normalize existing runner/plugin artifacts into schema v1.

    This is the migration bridge.  It never trusts log prose for identifiers:
    identifiers come from structured evidence/state files or explicit arguments.
    """
    artifacts = Path(args.artifacts_dir or os.environ.get("RUNNER_TEMP", "."))
    existing_path = Path(args.existing or (artifacts / "round-outcome.json"))
    existing: dict[str, Any] | None = None
    if existing_path.is_file() and existing_path.stat().st_size > 0:
        # An invalid plugin outcome must fail closed; never paper over it.
        existing = load_outcome(existing_path)

    home = args.home or os.environ.get("HOME", "/root")
    cfg = Path(home) / ".config" / "opencode"
    evidence_path = args.evidence_file or str(cfg / "quota-429-evidence.json")
    evidence = _read_json(evidence_path)
    round_end = _read_json(artifacts / "round-end.json") or {}

    round_200 = None
    if args.round_200_count not in (None, ""):
        m = re.sub(r"[^0-9]", "", str(args.round_200_count))[:9]
        if m:
            round_200 = int(m)
    if round_200 is None:
        round_200 = _read_count(artifacts / "round-200-count")
    had_marker = (artifacts / "round-had-success").is_file()
    had_healthy = bool(had_marker or (round_200 or 0) > 0)
    if existing is not None:
        had_healthy = bool(existing.get("had_healthy_turn")) or had_healthy
        round_200 = max(int(existing.get("healthy_turn_count") or 0), int(round_200 or 0))

    watcher_stop = str(args.watcher_stop or "").strip().lower() == "true"
    outcome = str(args.outcome or "").strip()
    reason = str(args.watcher_reason or "").strip()
    if not reason:
        reason = str(round_end.get("reason") or "")
    if reason.startswith("auto-continue: "):
        reason = reason[len("auto-continue: "):]
    quota_stop = str(args.quota_stop or "").strip().lower() == "true"
    select_reason = str(args.select_reason or "")
    select_outcome = str(args.select_outcome or "")
    restore_outcome = str(args.restore_outcome or "")
    round_success_legacy = str(args.round_success or "").strip().lower() == "true"
    budget_timeout = str(args.budget_timeout or "").strip().lower() == "true"
    recovery = str(args.recovery or "").strip().lower() == "true"

    provider = str(args.provider or round_end.get("provider") or "").strip()
    session_id = str(args.session_id or (existing or {}).get("session_id") or "").strip()
    ev_rec: dict[str, Any] = {}
    if not session_id or not provider:
        ev_sid, ev_rec = _select_evidence_session(
            evidence, run_id=str(args.run_id or ""), provider=provider, session_id=session_id
        )
        if ev_sid:
            session_id = session_id or ev_sid
            if not provider:
                provider = str(ev_rec.get("provider") or "").strip()
    if not session_id:
        session_id = _bound_session_from_home(home)
    if not session_id:
        session_id = "ses_unavailable"
    if not provider:
        provider = "opencode"
    lane_arg = args.lane
    lane: int
    if lane_arg not in (None, ""):
        lane = int(lane_arg)
    elif existing is not None and "lane" in existing:
        lane = int(existing["lane"])
    elif _is_int(ev_rec.get("lane")):
        lane = int(ev_rec["lane"])
    elif is_alias_provider(provider):
        try:
            lane = int(provider.rsplit("x", 1)[1])
        except Exception:
            lane = 0
    else:
        lane = 0

    exit_ip = str(args.exit_ip or (existing or {}).get("exit_ip") or ev_rec.get("egress_ip") or "")
    upstream = str(args.upstream or (existing or {}).get("upstream") or ev_rec.get("upstream") or "")
    if not exit_ip or not upstream:
        proxy = _read_json(cfg / "exit-proxy.json") or {}
        exit_ip = exit_ip or str(proxy.get("egress_ip") or "")
        upstream = upstream or str(proxy.get("upstream") or "")
    scope = scope_for_provider(provider)
    route_lease_id = str(args.route_lease_id or (existing or {}).get("route_lease_id") or "")
    if not route_lease_id:
        route_lease_id = make_route_lease_id(scope, lane, provider, upstream, exit_ip)

    # Terminal classification from structured inputs. Runner-level terminal
    # facts (watcher stop / budget timeout / canonical quota stop) override a
    # plugin outcome so a stale or optimistic healthy marker can never hide a
    # forced termination. Otherwise a valid plugin outcome is authoritative.
    terminal = ""
    error_code = str(args.error_code or "").strip()
    round_end_extra_arg = str(getattr(args, "round_end_extra", "") or "").strip().lower() == "true"
    auth_re = re.compile(r"auth|401|403|credential|unauthorized", re.I)
    rate_re = re.compile(r"rate.?limit|\b429\b", re.I)
    quota_re = re.compile(r"quota|free[- ]limit|FreeUsageLimit|provider\.free-limit|free usage limit", re.I)
    transport_re = re.compile(r"transport|timeout|timed out|network|ECONN|ETIMEDOUT|connection", re.I)
    if args.terminal:
        terminal = str(args.terminal)
    elif watcher_stop:
        if reason.lower().startswith("idle timeout"):
            terminal = "aborted"
            error_code = error_code or "idle_session_stop"
        elif quota_stop or quota_re.search(reason):
            terminal = "quota_free_limit"
            error_code = error_code or "provider.free-limit"
        elif auth_re.search(reason):
            terminal = "auth_error"
        elif rate_re.search(reason):
            terminal = "rate_limit"
        elif transport_re.search(reason):
            terminal = "transport_error"
        else:
            terminal = "internal_error"
    elif outcome == "cancelled":
        terminal = "aborted"
        error_code = error_code or "cancelled"
    elif restore_outcome and restore_outcome != "success":
        terminal = "infra_error"
        error_code = error_code or "restore_failed"
    elif select_outcome == "failure":
        if quota_re.search(select_reason):
            terminal = "quota_free_limit"
            error_code = error_code or "provider.free-limit"
        else:
            terminal = "infra_error"
            error_code = error_code or "egress_select_failed"
    elif budget_timeout:
        terminal = "internal_error"
        error_code = "budget_timeout"
    elif quota_stop or quota_re.search(select_reason):
        terminal = "quota_free_limit"
        error_code = error_code or "provider.free-limit"
    elif existing is not None:
        terminal = str(existing.get("terminal") or "")
        error_code = error_code or str(existing.get("error_code") or "")
    elif outcome == "success":
        terminal = "healthy" if had_healthy else "internal_error"
        if not had_healthy:
            error_code = error_code or "no_healthy_turn"
    elif outcome in ("failure", "skipped"):
        err_txt = ""
        errors_file = artifacts / "opencode-errors.txt"
        if errors_file.is_file():
            try:
                err_txt = errors_file.read_text(encoding="utf-8", errors="replace")[-4096:]
            except Exception:
                err_txt = ""
        if quota_re.search(err_txt):
            terminal = "quota_free_limit"
            error_code = error_code or "provider.free-limit"
        elif auth_re.search(err_txt):
            terminal = "auth_error"
        elif rate_re.search(err_txt):
            terminal = "rate_limit"
        elif transport_re.search(err_txt):
            terminal = "transport_error"
        else:
            terminal = "internal_error"
            error_code = error_code or ("run_skipped" if outcome == "skipped" else "run_failed")
    else:
        terminal = "internal_error"
        error_code = error_code or "unknown_run_outcome"
    if terminal not in TERMINALS:
        raise OutcomeError(f"unmapped terminal: {terminal}")
    if error_code == "" and terminal == "quota_free_limit":
        error_code = "provider.free-limit"
    if terminal == "quota_free_limit" and not quota_stop and (round_end.get("extraExit") is True or round_end_extra_arg):
        # Alias-lane extra exit is lane-scoped quota evidence, never canonical.
        scope = "lane"

    error_streak = args.error_streak
    if error_streak in (None, ""):
        if existing is not None:
            error_streak = int(existing.get("error_streak") or 0)
        else:
            try:
                error_streak = int(ev_rec.get("streak") or 0)
            except Exception:
                error_streak = 0
            if terminal == "quota_free_limit" and error_streak <= 0:
                error_streak = 3
    else:
        error_streak = int(error_streak)

    now = int(args.now) if args.now else int(time.time())
    ended_at = str((existing or {}).get("ended_at") or _iso_from_epoch(now))
    run_id = str(args.run_id or (existing or {}).get("run_id") or os.environ.get("GITHUB_RUN_ID") or "local")
    # Reuse an existing outcome id only when the existing contract still
    # describes the same terminal; a runner fact that overrides a stale
    # optimistic outcome gets a fresh deterministic id.
    existing_id = ""
    if existing is not None and str(existing.get("terminal") or "") == terminal:
        existing_id = str(existing.get("outcome_id") or "")
    # Contract: success means the round completed normally; sticky
    # round-had-success never makes a quota-forced end a success.
    success = terminal == "healthy"
    out: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION,
        "outcome_id": str(getattr(args, "outcome_id", "") or existing_id),
        "run_id": run_id,
        "terminal": terminal,
        "success": success,
        "had_healthy_turn": had_healthy,
        "healthy_turn_count": int(round_200 or 0),
        "session_id": session_id,
        "route_lease_id": route_lease_id,
        "scope": scope,
        "provider": provider,
        "lane": lane,
        "exit_ip": exit_ip,
        "upstream": upstream,
        "error_streak": int(error_streak),
        "error_code": error_code,
        "source": str(args.source or (existing or {}).get("source") or "runner"),
        "recovery_run": recovery,
        "ended_at": ended_at,
        "round_success_legacy": round_success_legacy,
        "round_end_extra": bool(round_end.get("extraExit") is True or is_alias_provider(provider)),
    }
    if args.exit_code not in (None, ""):
        try:
            out["exit_code"] = int(args.exit_code)
        except Exception:
            out["exit_code"] = None
    elif existing is not None and existing.get("exit_code") is not None:
        out["exit_code"] = existing.get("exit_code")
    else:
        out["exit_code"] = None
    if not out["outcome_id"]:
        out["outcome_id"] = make_outcome_id(
            out["run_id"], out["terminal"], out["session_id"], out["route_lease_id"], out["ended_at"], out["error_code"]
        )
    return canonicalize_outcome(out)


def _summary(obj: dict[str, Any]) -> dict[str, Any]:
    return {
        "schema_version": obj.get("schema_version"),
        "outcome_id": obj.get("outcome_id"),
        "run_id": obj.get("run_id"),
        "terminal": obj.get("terminal"),
        "success": obj.get("success"),
        "scope": obj.get("scope"),
        "provider": obj.get("provider"),
        "lane": obj.get("lane"),
        "had_healthy_turn": obj.get("had_healthy_turn"),
        "healthy_turn_count": obj.get("healthy_turn_count"),
        "error_streak": obj.get("error_streak"),
        "error_code": obj.get("error_code"),
        "session": redact_sid(obj.get("session_id")),
        "route_lease_id": obj.get("route_lease_id"),
    }


def _add_build_args(p: argparse.ArgumentParser) -> None:
    p.add_argument("--out", required=True)
    p.add_argument("--existing", default="")
    p.add_argument("--artifacts-dir", default="")
    p.add_argument("--evidence-file", default="")
    p.add_argument("--home", default="")
    p.add_argument("--run-id", default="")
    p.add_argument("--now", type=int, default=0)
    p.add_argument("--outcome", default="")
    p.add_argument("--terminal", default="")
    p.add_argument("--watcher-stop", default="")
    p.add_argument("--watcher-reason", default="")
    p.add_argument("--round-success", default="")
    p.add_argument("--round-200-count", default="")
    p.add_argument("--quota-stop", default="")
    p.add_argument("--round-end-extra", default="")
    p.add_argument("--select-outcome", default="")
    p.add_argument("--select-reason", default="")
    p.add_argument("--restore-outcome", default="")
    p.add_argument("--budget-timeout", default="")
    p.add_argument("--recovery", default="")
    p.add_argument("--exit-code", default="")
    p.add_argument("--session-id", default="")
    p.add_argument("--route-lease-id", default="")
    p.add_argument("--provider", default="")
    p.add_argument("--lane", default="")
    p.add_argument("--exit-ip", default="")
    p.add_argument("--upstream", default="")
    p.add_argument("--error-streak", default="")
    p.add_argument("--error-code", default="")
    p.add_argument("--source", default="")
    p.add_argument("--outcome-id", default="")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="unified CI round-outcome contract")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_val = sub.add_parser("validate")
    p_val.add_argument("--file", required=True)

    p_build = sub.add_parser("build-legacy")
    _add_build_args(p_build)

    p_sum = sub.add_parser("summary")
    p_sum.add_argument("--file", required=True)

    args = parser.parse_args(argv)
    if args.cmd == "validate":
        try:
            obj = load_outcome(args.file)
        except OutcomeError as exc:
            print("valid=false")
            print(f"error={exc}")
            return 2
        print("valid=true")
        for k, v in _summary(obj).items():
            print(f"{k}={v}")
        return 0
    if args.cmd == "summary":
        try:
            obj = load_outcome(args.file)
        except OutcomeError as exc:
            print(f"valid=false\nerror={exc}")
            return 2
        for k, v in _summary(obj).items():
            print(f"{k}={v}")
        return 0
    if args.cmd == "build-legacy":
        try:
            out = build_legacy_outcome(args)
            write_json_atomic(args.out, out)
        except OutcomeError as exc:
            print(f"valid=false\nerror={exc}", file=sys.stderr)
            return 2
        print(f"outcome_file={args.out}")
        print(f"valid=true")
        for k, v in _summary(out).items():
            print(f"{k}={v}")
        return 0
    return 64


if __name__ == "__main__":
    sys.exit(main())
