#!/usr/bin/env python3
"""Staging Readiness Gate -- orchestrator.

Runs the readiness phases against ONE image digest and emits a verdict plus an
evidence record. Every phase is blocking: per Tom (2026-07-24) any REAL failure is a
whole failure. The only tiering is REAL vs TRANSIENT (see config/transient.yaml).

SAFETY: this refuses to run against anything but dev. Staging is being refactored and
nothing here may touch it. The guard fails closed -- an unknown env is refused.

Usage:
    ./run_gate.py --digest sha256:... --sha-tag sha-1a2b3c4d --target-env dev
    ./run_gate.py --digest sha256:... --sha-tag sha-1a2b3c4d --target-env dev --dry-run
    ./run_gate.py --list
"""

import argparse
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
CONFIG = HERE / "config"
EVIDENCE = HERE / "evidence"

# ---- the safety guard -------------------------------------------------------
# Fail closed. Only dev may be targeted until staging's refactor is done and Tom
# explicitly lifts this. Adding an env here is a deliberate, reviewable act.
ALLOWED_ENVS = {"dev"}

RESULT_PASS = "PASS"
RESULT_FAIL = "FAIL"
RESULT_FLAKY = "FLAKY"          # passed, but only after a transient retry
RESULT_STUB = "SKIPPED_STUB"    # not implemented -> gate cannot say READY
RESULT_BLOCKED = "BLOCKED"      # a dependency failed


def _load_yaml(path):
    """Minimal YAML support so the harness has no install step.

    Uses PyYAML when available; otherwise falls back to a tiny parser that handles
    the subset used by this repo's config (nested maps, lists of maps, scalars).
    """
    try:
        import yaml  # type: ignore
        with open(path) as fh:
            return yaml.safe_load(fh)
    except ImportError:
        return _mini_yaml(path)


def _coerce(v):
    v = v.strip()
    if v.startswith(('"', "'")) and v.endswith(('"', "'")) and len(v) >= 2:
        return v[1:-1]
    if v in ("true", "false"):
        return v == "true"
    if re.fullmatch(r"-?\d+", v):
        return int(v)
    if re.fullmatch(r"-?\d*\.\d+", v):
        return float(v)
    if v == "[]":
        return []
    if v.startswith("[") and v.endswith("]"):
        inner = v[1:-1].strip()
        return [_coerce(x) for x in inner.split(",")] if inner else []
    return v


def _mini_yaml(path):
    """Parse the config subset: top-level keys -> list-of-maps or scalars."""
    root, stack = {}, [(-1, root)]
    with open(path) as fh:
        for raw in fh:
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            indent = len(line) - len(line.lstrip())
            body = line.strip()
            while stack and indent <= stack[-1][0] and len(stack) > 1:
                stack.pop()
            parent = stack[-1][1]
            if body.startswith("- "):
                item_body = body[2:].strip()
                if not isinstance(parent, list):
                    continue
                if ":" in item_body:
                    k, _, v = item_body.partition(":")
                    node = {k.strip(): _coerce(v)} if v.strip() else {k.strip(): {}}
                    parent.append(node)
                    stack.append((indent, node))
                    if not v.strip():
                        stack.append((indent + 1, node[k.strip()]))
                else:
                    parent.append(_coerce(item_body))
            else:
                k, _, v = body.partition(":")
                k = k.strip()
                if v.strip():
                    if isinstance(parent, dict):
                        parent[k] = _coerce(v)
                else:
                    child = []
                    # peek: decide list vs map by the next meaningful line
                    child = {} if not _next_is_list(path, raw) else []
                    if isinstance(parent, dict):
                        parent[k] = child
                    stack.append((indent, child))
    return root


def _next_is_list(path, current_line):
    """Look ahead to see whether the block under a key is a list."""
    with open(path) as fh:
        lines = fh.readlines()
    try:
        idx = lines.index(current_line)
    except ValueError:
        return False
    for nxt in lines[idx + 1:]:
        if not nxt.strip() or nxt.lstrip().startswith("#"):
            continue
        return nxt.lstrip().startswith("- ")
    return False


def guard_env(target_env):
    if target_env not in ALLOWED_ENVS:
        sys.stderr.write(
            f"\nREFUSED: target_env={target_env!r} is not permitted.\n"
            f"This gate may only run against: {sorted(ALLOWED_ENVS)}.\n"
            "Staging is being refactored and nothing here may touch it.\n"
            "Lifting this requires editing ALLOWED_ENVS deliberately.\n\n"
        )
        sys.exit(2)


def classify(output, transient_cfg, attempts_left):
    """Return (is_transient, reason). Default deny: unknown failures are REAL."""
    for rule in transient_cfg.get("never_transient", []) or []:
        pat = rule.get("pattern") if isinstance(rule, dict) else None
        if pat and re.search(pat, output, re.I):
            return False, f"never-transient: {rule.get('reason', pat)}"
    if attempts_left <= 0:
        return False, "retry budget exhausted"
    for rule in transient_cfg.get("transient_patterns", []) or []:
        pat = rule.get("pattern") if isinstance(rule, dict) else None
        if pat and re.search(pat, output, re.I):
            return True, rule.get("reason", pat)
    return False, "unrecognised failure (default deny)"


def run_phase(phase, ctx, transient_cfg):
    """Execute one phase with transient-aware retry. Returns a record dict."""
    pid = phase.get("id")
    status = phase.get("status", "stub")
    rec = {
        "id": pid,
        "title": phase.get("title", pid),
        "status": status,
        "attempts": 0,
        "duration_s": 0,
        "result": None,
        "transient_retries": [],
    }
    if phase.get("ticket"):
        rec["ticket"] = phase["ticket"]

    if status != "real":
        rec["result"] = RESULT_STUB
        rec["note"] = f"not implemented ({phase.get('ticket', 'no ticket')})"
        return rec

    runner = HERE / str(phase.get("runner", ""))
    if not runner.exists():
        rec["result"] = RESULT_FAIL
        rec["note"] = f"runner missing: {runner}"
        return rec

    budget = int(phase.get("retry_budget", 0))
    timeout = int(phase.get("timeout_s", 1800))
    started = time.time()

    while True:
        rec["attempts"] += 1
        env = dict(os.environ, **ctx)
        try:
            proc = subprocess.run(
                ["bash", str(runner)],
                capture_output=True, text=True, timeout=timeout, env=env,
            )
            out = (proc.stdout or "") + (proc.stderr or "")
            ok = proc.returncode == 0
        except subprocess.TimeoutExpired:
            out, ok = f"phase timed out after {timeout}s", False

        if ok:
            rec["duration_s"] = round(time.time() - started, 1)
            rec["result"] = RESULT_FLAKY if rec["attempts"] > 1 else RESULT_PASS
            return rec

        attempts_left = budget - (rec["attempts"] - 1)
        is_transient, reason = classify(out, transient_cfg, attempts_left)
        if is_transient:
            rec["transient_retries"].append({"attempt": rec["attempts"], "reason": reason})
            time.sleep(min(60, 5 * (2 ** (rec["attempts"] - 1))))  # backoff
            continue

        rec["duration_s"] = round(time.time() - started, 1)
        rec["result"] = RESULT_FAIL
        rec["reason"] = reason
        rec["output_tail"] = out[-4000:]
        return rec


def main():
    ap = argparse.ArgumentParser(description="Staging Readiness Gate")
    ap.add_argument("--digest", help="immutable image digest under test (sha256:...)")
    ap.add_argument("--sha-tag", default="", help="human-readable sha-<commit> tag")
    ap.add_argument("--target-env", default="dev", help="ONLY 'dev' is permitted")
    ap.add_argument("--only", default="", help="comma-separated phase ids to run")
    ap.add_argument("--dry-run", action="store_true", help="plan only, run nothing")
    ap.add_argument("--list", action="store_true", help="list phases and exit")
    ap.add_argument("--deploy-dark", action="store_true",
                    help="deploy the digest to the dark (0-weight canary) color, run phases "
                         "against it, then cut over on green / park on red. Dev-only, and a "
                         "dry-run unless GATE_DEPLOY_EXECUTE=1.")
    ap.add_argument("--cutover-on-ready", action="store_true",
                    help="with --deploy-dark: promote (pingpong weight shift) if the verdict "
                         "is READY. Without it, a green run still leaves the dark color parked.")
    args = ap.parse_args()

    phases = (_load_yaml(CONFIG / "phases.yaml") or {}).get("phases", []) or []
    transient_cfg = _load_yaml(CONFIG / "transient.yaml") or {}

    if args.list:
        print(f"{'PHASE':<22} {'STATUS':<6} {'DESTRUCTIVE':<12} DEPENDS ON")
        for p in phases:
            print(f"{p.get('id',''):<22} {p.get('status',''):<6} "
                  f"{str(bool(p.get('destructive'))):<12} {p.get('depends_on') or []}")
        real = sum(1 for p in phases if p.get("status") == "real")
        print(f"\n{len(phases)} phases: {real} real, {len(phases)-real} stub")
        return 0

    if not args.digest:
        ap.error("--digest is required (the gate is artifact-scoped)")

    guard_env(args.target_env)

    selected = [p for p in phases
                if not args.only or p.get("id") in args.only.split(",")]

    ctx = {
        "GATE_DIGEST": args.digest,
        "GATE_SHA_TAG": args.sha_tag,
        "GATE_TARGET_ENV": args.target_env,
        "GATE_ROOT": str(HERE),
    }

    print(f"Staging Readiness Gate  digest={args.digest}  env={args.target_env}")
    print(f"{len(selected)} phases selected\n")

    if args.dry_run:
        for p in selected:
            print(f"  would run {p.get('id'):<22} status={p.get('status')}")
        if args.deploy_dark:
            print("  would deploy the digest to the dark (0-weight canary) color first,")
            print("  point the phases at it, then " +
                  ("cut over on green / park on red" if args.cutover_on_ready else "park it regardless"))
        return 0

    # ---- deploy the candidate as the DARK color (0-weight canary) before phases run ----
    deployed = False
    if args.deploy_dark:
        rc = subprocess.run(["bash", str(HERE / "deploy" / "deploy_dark.sh")],
                            env=dict(os.environ, **ctx)).returncode
        if rc != 0:
            print("\nVERDICT: NOT_READY  (dark-color deploy failed -- nothing was cut over)")
            return 1
        deployed = True
        # point the live-target phases at the dark endpoint the deploy resolved
        try:
            dark_url = open("/tmp/gate_dark_url").read().strip()
        except OSError:
            dark_url = ""
        if dark_url:
            for k in ("GATE_BOOT_URL", "GATE_E2E_BASE_URL", "GATE_SMOKE_URL",
                      "GATE_LOAD_TARGET_URL", "GATE_SLO_PROBE_URL"):
                ctx[k] = dark_url
            print(f"  phases will target the dark endpoint: {dark_url}\n")

    started = datetime.now(timezone.utc)
    records, done_ok = [], set()

    for p in selected:
        pid = p.get("id")
        deps = p.get("depends_on") or []
        unmet = [d for d in deps if d not in done_ok]
        if unmet:
            records.append({"id": pid, "result": RESULT_BLOCKED,
                            "note": f"dependency not green: {unmet}"})
            print(f"  {pid:<22} BLOCKED (deps: {unmet})")
            continue

        rec = run_phase(p, ctx, transient_cfg)
        records.append(rec)
        if rec["result"] in (RESULT_PASS, RESULT_FLAKY):
            done_ok.add(pid)
        print(f"  {pid:<22} {rec['result']}"
              + (f"  ({rec.get('reason')})" if rec.get("reason") else ""))

    # ---- verdict: any REAL failure, stub, or blocked phase => NOT ready -------
    failed = [r for r in records if r["result"] == RESULT_FAIL]
    stubs = [r for r in records if r["result"] == RESULT_STUB]
    blocked = [r for r in records if r["result"] == RESULT_BLOCKED]
    flaky = [r for r in records if r["result"] == RESULT_FLAKY]
    ready = not failed and not stubs and not blocked

    # ---- the cutover decision: green cuts over, anything else parks the dark color ----
    cutover_action = None
    if deployed:
        if ready and args.cutover_on_ready:
            print("\n[cutover] verdict READY -> promoting the dark color (pingpong weight shift)")
            rc = subprocess.run(["bash", str(HERE / "deploy" / "cutover.sh")],
                                env=dict(os.environ, **ctx)).returncode
            cutover_action = "cutover" if rc == 0 else "cutover_failed"
        else:
            why = "verdict NOT_READY" if not ready else "verdict READY but --cutover-on-ready not set"
            print(f"\n[rollback] {why} -> parking the dark color (no traffic ever moved)")
            subprocess.run(["bash", str(HERE / "deploy" / "rollback.sh")],
                           env=dict(os.environ, **ctx))
            cutover_action = "parked"

    record = {
        "gate_version": "0.1.0",
        "digest": args.digest,
        "sha_tag": args.sha_tag,
        "target_env": args.target_env,
        "started_at": started.isoformat(),
        "duration_s": round((datetime.now(timezone.utc) - started).total_seconds(), 1),
        "phases": records,
        "verdict": "READY" if ready else "NOT_READY",
        "blocking_failures": [r["id"] for r in failed],
        "unimplemented_phases": [r["id"] for r in stubs],
        "blocked_phases": [r["id"] for r in blocked],
        "flaky_phases": [r["id"] for r in flaky],
        "dark_deploy": deployed,
        "cutover_action": cutover_action,
        "waivers": [],
    }

    EVIDENCE.mkdir(exist_ok=True)
    safe = re.sub(r"[^A-Za-z0-9._-]", "_", args.digest)[:64]
    out = EVIDENCE / f"{started.strftime('%Y%m%dT%H%M%SZ')}-{safe}.json"
    out.write_text(json.dumps(record, indent=2))

    print(f"\nVERDICT: {record['verdict']}")
    if failed:
        print(f"  blocking failures : {record['blocking_failures']}")
    if stubs:
        print(f"  unimplemented     : {record['unimplemented_phases']}")
    if blocked:
        print(f"  blocked           : {record['blocked_phases']}")
    if flaky:
        print(f"  flaky (passed on retry): {record['flaky_phases']}")
    print(f"  evidence: {out}")

    return 0 if ready else 1


if __name__ == "__main__":
    sys.exit(main())
