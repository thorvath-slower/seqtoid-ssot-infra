# 09 — Semantic Versioning SSOT (the platform release version)

Companion to [08 — Platform Architecture & the SSOT](08-architecture-and-ssot.md), which
covers the *state/module* SSOT, and to the version/dependency audit
([`docs/VERSION-DEPENDENCY-SSOT-AUDIT.md`](../VERSION-DEPENDENCY-SSOT-AUDIT.md)), which
covers the *toolchain* SSOT. This doc covers the third axis: **the platform's own
semantic release version** — one canonical number that the platform's artifacts, images,
indexes, and managed resources all derive from, instead of being hand-set in many places.

## The two version axes (do not conflate them)

| Axis | What it answers | SSOT |
|---|---|---|
| **Toolchain / providers** | which Terraform + provider versions build the infra | `.terraform-version` and the symlinked `_shared/versions.tf` (bump once, every stack moves) |
| **Platform release** | which release of *our* platform this is | the repo-root **`VERSION`** file (this doc) |

Component pins that follow their own upstream cadence are **not** collapsed into the
platform version — they keep their own SSOT: the swipe engine fork tag (`v1.4.9-ucsf.N`),
the index-generation index version, and the AWS provider constraint. The platform version
is the release line those consumers *reference*; it does not rename them.

## Where the platform version lives

- **`VERSION`** (repo root) — a single semver literal (`X.Y.Z`, optionally
  `-prerelease` / `+build`). **The** source of truth; the only place a human edits the
  number. Everything else derives from it.
- **`_shared/platform.tf`** (in `templates/terraform-stack/`) — exposes
  `local.platform_version`, the Terraform-side mirror of `VERSION`. Symlinked into a stack
  as `platform.tf` exactly like `versions.tf`, so a stack stamps the version with no local
  copy of the number.

## How it can never drift

`bin/check-version-ssot` (wired into `make check`, `make version-check`, and the
`version-ssot` CI job) enforces, with no terraform and no cloud calls:

1. `VERSION` exists and is valid semver.
2. `_shared/platform.tf`'s `platform_version` **equals** `VERSION`.
3. Every stack `platform.tf` is a **symlink** to the shared file — never a divergent copy.

Any drift fails the build. That check is what turns "two representations" into "one
canonical version."

## How consumers derive from it

- **Terraform resources** — symlink `platform.tf` into the stack and stamp the version as a
  tag, e.g. `default_tags { tags = { Version = local.platform_version } }`. Adding a tag is
  an in-place update (no resource replacement).
- **Images / ECR semver tags** — read `VERSION` in CI to tag the artifact. *(Wired by
  SMP-1464; the ECR-tag CI step is that ticket's surface, not this one.)*
- **Index-generation** — the index artifact/version label reads `VERSION`. *(Wired by
  SMP-1463; the index-gen WDL prefix is that ticket's surface, not this one.)*

## Bumping the version

Edit `VERSION` **and** the literal in `_shared/platform.tf` in the same commit (one bump,
two lines — the check keeps them honest), following semver:

- **patch** (`0.1.0 → 0.1.1`) — backward-compatible infra fixes.
- **minor** (`0.1.0 → 0.2.0`) — backward-compatible additions.
- **major** (`0.1.0 → 1.0.0`) — breaking changes; `1.0.0` marks platform GA (it is
  deliberately pre-`1.0` today — the overhaul is pre-GA).

## Rollout status

- **Done here:** canonical `VERSION`, the shared `platform.tf` mechanism, the drift-check
  (local + CI), and end-to-end wiring demonstrated in the CI-validated
  `templates/terraform-stack/envs/dev/example` stack.
- **Deferred (follow-up):** adopting `platform.tf` + the `Version` stamp in the live
  `infra/state-foundation/*` and `infra/{app-registry,chaos-fis,dns-delegation}` stacks.
  That is a mirrored, all-envs rollout (parity rule) and is held for review because it
  touches live/held stacks — a tag-only change, so no resource replacement.
