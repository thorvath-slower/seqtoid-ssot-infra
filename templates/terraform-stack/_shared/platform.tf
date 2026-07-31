# =============================================================================
# Canonical PLATFORM semantic version -- THE single source of truth for the
# seqtoid platform's OWN release version. This is a different axis from
# versions.tf (which pins the Terraform + provider TOOLCHAIN): this local is
# the one number that the platform's own artifacts, images, indexes, and
# managed resources stamp so they are all traceable to a single release.
#
# SSOT rule (enforced -- see bin/check-version-ssot, run by `make check`/CI):
#   - The repo-root `VERSION` file is the human/CI-readable source of truth.
#   - `local.platform_version` here MUST equal that file. The check fails the
#     build if they drift, so the two representations can never disagree.
#
# Like versions.tf, this file is symlinked into every root stack as
# `platform.tf`: bump the number HERE and in `VERSION` (one bump, two lines)
# and every stack that references `local.platform_version` moves together --
# no per-stack edits.
#
#   # add the shared platform version to a new stack:
#   cd <stack-dir> && ln -s <relative>/_shared/platform.tf platform.tf
#   # then stamp it, e.g.:  default_tags { tags = { Version = local.platform_version } }
#
# NOT collapsed into this number: component pins that follow their own upstream
# cadence -- the swipe engine fork tag (v1.4.9-ucsf.N), the index-generation
# index version, and provider constraints. Those remain their own SSOT; this
# is the platform release line those consumers reference, not a rename of them.
# =============================================================================
locals {
  # Keep in exact sync with the repo-root VERSION file (enforced by CI).
  platform_version = "0.1.0"
}
