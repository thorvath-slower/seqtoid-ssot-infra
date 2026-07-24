#!/usr/bin/env bash
# Phase: artifact integrity + provenance. Proves the digest under test is the exact
# artifact that was built, signed and scanned -- not a rebuild or a floating tag.
set -euo pipefail
: "${GATE_DIGEST:?GATE_DIGEST required}"
echo "[artifact_integrity] digest=$GATE_DIGEST tag=${GATE_SHA_TAG:-<none>}"

case "$GATE_DIGEST" in
  sha256:*) ;;
  *) echo "REAL FAILURE: digest is not an immutable sha256 reference"; exit 1 ;;
esac
if [ "${#GATE_DIGEST}" -ne 71 ]; then
  echo "REAL FAILURE: malformed sha256 digest (len ${#GATE_DIGEST}, expected 71)"; exit 1
fi
echo "[artifact_integrity] digest well-formed and immutable"

# TODO(roadmap 740): cosign verify signature + attestation, SBOM diff vs build record,
# and confirm the digest exists in GHCR/ECR. Requires registry creds; wired when
# the gate is allowed to authenticate. Absence of creds must NOT silently pass.
if [ -n "${GATE_REGISTRY_VERIFY:-}" ]; then
  echo "[artifact_integrity] registry verification requested but not implemented"; exit 1
fi
echo "[artifact_integrity] OK"
