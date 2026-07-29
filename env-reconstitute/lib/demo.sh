#!/usr/bin/env bash
# Demo presentation layer for env-reconstitute. Sourced by the driver and by stages that opt in.
# It NEVER changes WHAT runs -- only HOW progress is shown: milestone-only lines, a live heartbeat
# over long-running commands (so a multi-minute terraform apply reads as forward motion, not a
# 10-minute hang or a wall of raw logs), per-step timing, and a bold LIVE finale.
#
# It is a no-op layer: when RECON_DEMO is unset the helpers run the wrapped command RAW and print
# nothing extra, so plain reconstitute behavior is byte-for-byte unchanged. Color degrades off a
# TTY or under NO_COLOR. Everything here is ASCII (no unicode) so it renders on any terminal and
# stays copy-safe.

# ---- color (ANSI escapes are ASCII; disabled off-tty, under NO_COLOR, or when demo is off) ----
# In a callable function so the driver can refresh it AFTER it parses --demo (the flag is set after
# this file is sourced). Stages get it right at source time -- RECON_DEMO is exported before they run.
demo_init_color() {
  if [ "${RECON_DEMO:-0}" = "1" ] && [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    _D_G=$'\033[32m'; _D_C=$'\033[36m'; _D_Y=$'\033[33m'; _D_R=$'\033[31m'
    _D_DIM=$'\033[2m'; _D_B=$'\033[1m'; _D_0=$'\033[0m'
  else
    _D_G=""; _D_C=""; _D_Y=""; _D_R=""; _D_DIM=""; _D_B=""; _D_0=""
  fi
}
demo_init_color

demo_on() { [ "${RECON_DEMO:-0}" = "1" ]; }

# demo_since <start_epoch> -- human-readable elapsed, e.g. "6m10s".
demo_since() { local s=$(( $(date -u +%s) - ${1:-0} )); printf '%dm%02ds' $(( s / 60 )) $(( s % 60 )); }

# demo_milestone <text> -- a clean forward-progress line (cyan arrow).
demo_milestone() { demo_on && printf '  %s->%s %s\n' "$_D_C" "$_D_0" "$*"; return 0; }

# demo_ok <text> -- a green OK line.
demo_ok() { demo_on && printf '  %sOK%s %s\n' "$_D_G" "$_D_0" "$*"; return 0; }

# demo_banner <color> <line...> -- a boxed banner (used for the header and the LIVE finale).
demo_banner() {
  local c="$1"; shift
  printf '%s%s==================================================================%s\n' "$c" "$_D_B" "$_D_0"
  local line; for line in "$@"; do printf '%s%s %s%s\n' "$c" "$_D_B" "$line" "$_D_0"; done
  printf '%s%s==================================================================%s\n' "$c" "$_D_B" "$_D_0"
}

# run_with_heartbeat <label> <logfile> [--] <cmd...>
#   Runs cmd with its combined output streamed to <logfile>, and while it runs prints ONE heartbeat
#   line every RECON_DEMO_HEARTBEAT_SECS (default 15) showing elapsed time and -- for terraform --
#   a live "<done>/<planned> resources" count plus the resource currently being worked. Returns
#   cmd's exit status. When demo is OFF it simply execs the command RAW (unchanged), so wrapping a
#   call is always safe.
run_with_heartbeat() {
  local label="$1" log="$2"; shift 2
  [ "${1:-}" = "--" ] && shift
  if ! demo_on; then "$@"; return $?; fi

  local secs="${RECON_DEMO_HEARTBEAT_SECS:-15}"
  local start; start=$(date -u +%s)
  : > "$log"
  ( "$@" ) >"$log" 2>&1 &
  local pid=$!
  printf '  %s->%s %s %s(streaming -> %s)%s\n' "$_D_C" "$_D_0" "$label" "$_D_DIM" "$log" "$_D_0"

  while kill -0 "$pid" 2>/dev/null; do
    sleep "$secs"
    kill -0 "$pid" 2>/dev/null || break
    # Each substitution ends in `|| true`: grep returns nonzero on zero matches, and under the stages'
    # `set -eo pipefail` that would otherwise trip set -e and kill the heartbeat on its first tick.
    local done_n total cur
    done_n=$(grep -acE 'Creation complete|Modifications complete|Destruction complete' "$log" 2>/dev/null || true); [ -n "$done_n" ] || done_n=0
    total=$(grep -aoE 'Plan: [0-9]+ to add' "$log" 2>/dev/null | tail -1 | grep -oE '[0-9]+' || true)
    cur=$(grep -aoE '[A-Za-z0-9_."\[\]-]+: (Creating|Modifying|Destroying|Still creating|Still modifying|Still destroying)\.\.\.' "$log" 2>/dev/null | tail -1 | cut -c1-64 || true)
    local count_str; if [ -n "$total" ]; then count_str="${done_n}/${total} resources"; else count_str="${done_n} resources"; fi
    if [ -n "$cur" ]; then
      printf '     %s. %s  %s  |  %s%s\n' "$_D_DIM" "$(demo_since "$start")" "$count_str" "$cur" "$_D_0"
    else
      printf '     %s. %s  %s%s\n' "$_D_DIM" "$(demo_since "$start")" "$count_str" "$_D_0"
    fi
  done

  local rc=0; wait "$pid" || rc=$?
  if [ "$rc" = "0" ]; then
    demo_ok "$label  ($(demo_since "$start"))"
  else
    printf '  %sFAILED%s %s (%s) -- last log lines:\n' "$_D_R" "$_D_0" "$label" "$(demo_since "$start")"
    tail -20 "$log" | sed 's/^/    | /'
  fi
  return $rc
}
