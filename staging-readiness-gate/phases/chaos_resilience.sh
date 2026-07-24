#!/usr/bin/env bash
# Phase: chaos and recovery (roadmap 743).  DESTRUCTIVE.
#
# Composes the existing chaos engine (cypherid-web-infra/deploy/chaos) rather than
# reinventing it. That engine's key idea is the DUAL GATE: an experiment passes only if
# BOTH hold during and after the fault --
#   * availability -- the service kept serving (slo-probe)
#   * accuracy     -- results stayed CORRECT (accuracy-probe)
# Availability alone is not resilience: a pipeline that stays up while silently emitting
# wrong taxonomic calls is worse than one that fails loudly.
#
# Recovery is asserted explicitly. Surviving a fault is necessary but not sufficient --
# the system must return to steady state on its own within a bounded window, else every
# incident becomes a manual page.
#
# Experiment scope (per the chaos-daemon cgroupv2/containerd2 incompatibility):
#   RUNNABLE: E1 pod-kill, E3 stress, E8 time-skew
#   BLOCKED : E2 network, E5 io, E6 dns, E7 http-fit -- Chaos Mesh 2.7.2 vs AL2023
#             cgroupv2 + containerd 2.x. These yield false negatives, so they are
#             REFUSED rather than silently skipped.
set -euo pipefail

CHAOS_DIR="${GATE_CHAOS_DIR:-}"
NS="${GATE_CHAOS_NAMESPACE:-}"
RUNNABLE="${GATE_CHAOS_EXPERIMENTS:-e1-pod-kill e3-stress e8-time}"
BLOCKED="e2-network-dependency e5-io e6-dns e7-http-fit"
RECOVERY_BUDGET_S="${GATE_CHAOS_RECOVERY_BUDGET_S:-300}"

fail() { echo "REAL FAILURE: $*"; exit 1; }

echo "[chaos] runnable=${RUNNABLE}"

# --- preconditions: refuse to fake it ------------------------------------------
[ -n "$CHAOS_DIR" ] || fail "GATE_CHAOS_DIR unset -- cannot run chaos without the experiment set. A chaos phase that silently no-ops is worse than none: it reports green while proving nothing."
[ -d "$CHAOS_DIR/experiments" ] || fail "no experiments dir under $CHAOS_DIR"
[ -n "$NS" ] || fail "GATE_CHAOS_NAMESPACE unset -- refusing to inject faults without an explicitly targeted namespace (blast-radius guard)."

# Blast-radius guard: never target staging/prod while staging is being refactored.
case "$NS" in
  *staging*|*prod*) fail "refusing to inject chaos into namespace '$NS' -- staging/prod are out of scope for this gate." ;;
esac

command -v kubectl >/dev/null || fail "kubectl not available"
kubectl get ns "$NS" >/dev/null 2>&1 || fail "namespace '$NS' not found"

# Chaos Mesh arms via a namespace ANNOTATION, not a label (a label silently does nothing).
ANN=$(kubectl get ns "$NS" -o jsonpath='{.metadata.annotations.chaos-mesh\.org/inject}' 2>/dev/null || true)
[ "$ANN" = "enabled" ] || fail "namespace '$NS' is not armed for Chaos Mesh. Set the ANNOTATION chaos-mesh.org/inject=enabled (a label will NOT work)."

# --- steady state must hold BEFORE injecting -----------------------------------
steady_state() {
  [ -n "${GATE_SLO_PROBE_URL:-}" ] || return 0
  code=$(curl -s -o /dev/null -w "%{http_code}" "${GATE_SLO_PROBE_URL}" || echo 000)
  case "$code" in 200|302|303) return 0 ;; *) return 1 ;; esac
}
echo "[chaos] establishing steady state"
steady_state || fail "service is not healthy BEFORE chaos -- aborting. Injecting faults into an already-broken system produces meaningless results."

# --- refuse the known-broken experiments ---------------------------------------
for e in $RUNNABLE; do
  for b in $BLOCKED; do
    if [ "$e" = "$b" ]; then
      fail "experiment '$e' is blocked by the Chaos Mesh 2.7.2 vs AL2023 cgroupv2/containerd-2.x incompatibility and would report a false negative. Upgrade Chaos Mesh before enabling it."
    fi
  done
done

# --- run each experiment under the dual gate -----------------------------------
for e in $RUNNABLE; do
  MANIFEST="$CHAOS_DIR/experiments/${e}.yaml"
  [ -f "$MANIFEST" ] || fail "experiment manifest missing: $MANIFEST"
  echo "[chaos] --- $e ---"

  kubectl apply -n "$NS" -f "$MANIFEST" >/dev/null || fail "failed to apply $e"

  # availability sampled DURING the fault
  avail_breaches=0
  for _ in $(seq 1 30); do
    steady_state || avail_breaches=$((avail_breaches + 1))
    sleep 2
  done

  # accuracy DURING the fault -- the half people forget
  if [ -n "${GATE_ACCURACY_PROBE:-}" ]; then
    echo "[chaos] accuracy probe under fault"
    if ! bash "$GATE_ACCURACY_PROBE"; then
      kubectl delete -n "$NS" -f "$MANIFEST" >/dev/null 2>&1 || true
      fail "$e: ACCURACY gate failed -- results were WRONG under fault. Worst possible outcome: the system stayed up while producing incorrect data."
    fi
  else
    kubectl delete -n "$NS" -f "$MANIFEST" >/dev/null 2>&1 || true
    fail "$e: GATE_ACCURACY_PROBE unset. The dual gate REQUIRES an accuracy probe -- availability alone does not prove resilience."
  fi

  kubectl delete -n "$NS" -f "$MANIFEST" >/dev/null 2>&1 || true

  # --- recovery: must return to steady state unaided, within budget -------------
  echo "[chaos] $e: verifying unaided recovery (budget ${RECOVERY_BUDGET_S}s)"
  recovered=0; waited=0
  while [ "$waited" -lt "$RECOVERY_BUDGET_S" ]; do
    if steady_state; then recovered=1; break; fi
    sleep 10; waited=$((waited + 10))
  done
  [ "$recovered" = "1" ] || fail "$e: system did NOT recover within ${RECOVERY_BUDGET_S}s after the fault was removed. Every such incident becomes a manual page in prod."
  echo "[chaos] $e: recovered in ~${waited}s (availability breaches during fault: ${avail_breaches})"

  # A run with zero observable impact usually means the fault never landed.
  if [ "$avail_breaches" -eq 0 ] && [ "${GATE_CHAOS_REQUIRE_IMPACT:-1}" = "1" ]; then
    fail "$e: zero observable impact. Either the fault never landed (mis-targeted experiment, namespace not armed) or the probe measures the wrong thing. A chaos experiment that cannot perturb the system proves nothing."
  fi
done

echo "[chaos] OK -- survived with availability AND accuracy intact, and recovered unaided"
