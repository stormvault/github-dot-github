# Repository Instructions for stormvault/github-dot-github

## Architecture & Branch Topology
- **Default integration branch:** `devel`. All feature, fix, and epic branches MUST be cut from `devel` and merged into `devel` via Pull Request.
- **Protected production branch:** `main`. Only receives PRs from `devel` (via **Merge Commit**, never squash) and bot-authored `release-please--branches--main` release PRs.
- **Immutable history:** Never force-push `main`, `devel`, or `v*` release tags.
- **Maintainer / Global CODEOWNER:** `@ncouture`.

## Commit & Release Conventions
- Use [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `feat!:`, `chore:`, `docs:`, `ci:`, `refactor:`, `test:`).
- Dual-track `release-please` manages beta releases on `devel` (`release-please-config-beta.json` -> `CHANGELOG-BETA.md`) and stable releases on `main` (`release-please-config.json` -> `CHANGELOG.md`).
- Never pass `release-type:` as a `release-please-action` workflow input (manifest mode silently ignores `config-file` if `release-type` is passed in `with:`).

## GitHub Actions Security Lab Requirements (Mandatory)
When creating or modifying any workflow under `.github/workflows/`:
1. Declare top-level `permissions: {}` (deny-all) and grant minimal per-job `permissions:` only where needed.
2. Pin 100% of third-party `uses:` references to full 40-character commit SHAs with `# ratchet:<owner>/<action>@<tag>` annotations (only verified SLSA reusable watcher workflows may use `# ratchet:exclude` on a full semver tag).
3. Pass `persist-credentials: false` on every `actions/checkout` step.
4. NEVER use `pull_request_target`, untrusted `workflow_run` execution, or `issue_comment` code execution.
5. NEVER interpolate `${{ github.event.* }}`, `${{ github.head_ref }}`, `${{ inputs.* }}`, or `${{ secrets.* }}` inside any `run:` block. Pass dynamic values via step `env:` and double-quote `"$VAR"` under `set -euo pipefail`.
6. Isolate build jobs from SLSA provenance attestation jobs (`id-token: write`, `attestations: write`, `contents: read` — never grant `contents: write` to the attestation job).
7. Never hardcode personal usernames, organization names, secrets, or tokens in source files, workflows, or scripts.
