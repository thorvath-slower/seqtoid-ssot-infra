#!/usr/bin/env bash
# Persistent vs ephemeral tier definitions -- the two reconstitute mechanisms (Tom, 2026-07-26):
#
#   A. FULL (default, RECON_MODE_TIER=full): every stack is ephemeral. Build the whole env from nothing,
#      test it, tear it all down. The sellable clean-room / "build it, blow it up, blow it away" loop.
#
#   B. FAST (RECON_MODE_TIER=fast): keep the PERSISTENT tier up between spins and only cycle the ephemeral
#      tier. The long-pole, rarely-changing layers -- foundation (VPC/EKS/KMS, ~15-20m) and search
#      (OpenSearch domain + its ~2.55M-doc index, ~15m) -- stay live; data (restored from the seed
#      snapshot), app, addons, workflows are rebuilt. Two on-demand escape hatches keep the single command
#      in control of the persistent tier:
#         RECON_PERSIST_UPDATE=1   -- provision ALSO re-applies the persistent tier (land config changes)
#         RECON_PERSIST_TEARDOWN=1 -- teardown ALSO destroys the persistent tier (true full cleanup)
#
# The data SEED (Aurora snapshot, RECON_DB_SNAPSHOT) is the other half of "data-with-data": data is
# ephemeral but restores its rows from the persistent seed, so no re-import.

# Long-pole / rarely-changing stacks kept up in the fast path. foundation must be first-created /
# last-destroyed; search sits next to it (VPC-attached, holds the persistent index).
RECON_PERSISTENT_TIER="state-foundation/foundation state-foundation/search"

# recon_is_persistent <stack> -> 0 (true) if the stack is in the persistent tier.
recon_is_persistent() {
  case " ${RECON_PERSISTENT_TIER} " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# recon_skip_provision <stack> -> 0 (true) if provision should SKIP this stack this run.
# Only in fast mode, only persistent-tier stacks, and only when NOT asked to update them.
recon_skip_provision() {
  [ "${RECON_MODE_TIER:-full}" = "fast" ] || return 1
  recon_is_persistent "$1" || return 1
  [ "${RECON_PERSIST_UPDATE:-0}" = "1" ] && return 1
  return 0
}

# recon_skip_teardown <stack> -> 0 (true) if teardown should SKIP (keep up) this stack this run.
# Only in fast mode, only persistent-tier stacks, and only when NOT asked to tear them down.
recon_skip_teardown() {
  [ "${RECON_MODE_TIER:-full}" = "fast" ] || return 1
  recon_is_persistent "$1" || return 1
  [ "${RECON_PERSIST_TEARDOWN:-0}" = "1" ] && return 1
  return 0
}
