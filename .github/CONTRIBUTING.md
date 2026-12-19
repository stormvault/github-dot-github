# Contributing to stormvault/github-dot-github

Thank you for contributing to `stormvault/github-dot-github`! This repository follows a hardened dual-branch (`devel` -> `main`) workflow with automated `release-please` versioning and strict GitHub Actions Security Lab controls.

## Branch & Release Model

- **`devel` (Default Integration Branch):** All feature, fix, and epic pull requests MUST target `devel`. Merging to `devel` drives automated beta prereleases (`vX.Y.Z-beta.N`) via `release-please`.
- **`main` (Protected Production Branch):** Accepts pull requests **ONLY** from `devel` (and bot-authored `release-please--branches--main` release PRs), enforced by the `enforce-main-source-branch` required status check.
- **No Force-Pushing Protected Branches:** Both `main` and `devel` prohibit force pushes and deletion to preserve immutable tag ancestry and SLSA v1.2 Source Track integrity.

### Day-to-Day Development Flow

1. Sync your local branches before starting work:
   ```bash
   git fetch --all --prune --tags
   git switch devel
   git pull --ff-only origin devel
   ```
2. Create a topic branch from `devel`:
   ```bash
   git switch -c feat/<short-description> devel
   ```
3. Make atomic, **signed** commits (GPG or SSH commit signing recommended/enforced) using **Conventional Commits**:
   - `feat: ...` -> bumps minor version (or minor pre-1.0)
   - `fix: ...` -> bumps patch version
   - `feat!: ...` or `BREAKING CHANGE:` footer -> bumps major version (or minor pre-1.0; use `Release-As: 1.0.0` to graduate)
   - `docs:`, `chore:`, `ci:`, `refactor:`, `test:` -> non-releasing maintenance commits
4. Rebase your feature branch onto the latest `devel` before opening a PR (never rebase `devel` or `main` themselves):
   ```bash
   git fetch origin devel
   git rebase origin/devel
   ```
5. Open a Pull Request targeting **`devel`**. All PRs require passing status checks (`workflow-security-audit` and any project CI checks) and `@ncouture` review.

### Promoting `devel` to `main` (Maintainers)

1. Open a promotion PR from `devel` -> `main`.
2. Merge using a **Merge Commit** (never squash-merge `devel` -> `main`, so shared commit ancestry is preserved).
3. Wait for `release-please` on `main` to open and merge the stable production release PR (`vX.Y.Z`).
4. Immediately back-merge `main` into `devel` and sync `.release-please-manifest-beta.json` to the newly released stable version (using `scripts/sync_upstream.sh --post-release-sync` if using the `/github-dot-github` skill).

## Workflow & Security Requirements

If your pull request modifies `.github/workflows/*.yml`:

- Every workflow MUST declare top-level `permissions: {}` and grant only minimal per-job permissions.
- Every third-party `uses:` action MUST be pinned to a full 40-character commit SHA with `# ratchet:<owner>/<action>@<ref>` comments.
- Every `actions/checkout` step MUST set `persist-credentials: false`.
- NEVER use `pull_request_target`, untrusted `workflow_run` execution, or `${{ github.event.* }}` / `${{ github.head_ref }}` / `${{ inputs.* }}` / `${{ secrets.* }}` inside `run:` blocks. Pass dynamic values via step `env:` and double-quote variables under `set -euo pipefail`.

## Code of Conduct

Participation in this project is governed by our [Code of Conduct](CODE_OF_CONDUCT.md).
