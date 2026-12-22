---
name: github-dot-github
description: Provision, harden, and audit GitHub repository `.github/` directories, account-level `.github` and `.github-private` repositories, and dual-branch (`devel` -> `main`) CI/CD pipelines using `release-please`, `ratchet` 40-char commit SHA pinning, GitHub Security Lab hardening, and SLSA v1.2 Build and Source Track controls. Activate when invoked via `/github-dot-github` or when initializing, retrofitting, or auditing GitHub governance, Rulesets, Environments, workflows, or organization `.github` defaults.
---

# GitHub `.github` provisioning, dual-branch CI/CD, and security hardening

Use this skill to create new hardened repositories, retrofit existing repositories, or provision organization and personal `.github` / `.github-private` special repositories.

## Non-negotiable invariants

* Never hardcode any GitHub username or organization name in files, commands, or workflows. Resolve identity at runtime through `gh`, `git`, `$GITHUB_DEFAULT_OWNER`, or interactive prompts.
* Always use SSH remotes (`git@github.com:<OWNER>/<REPO>.git`), never HTTPS remotes.
* Keep `devel` as the GitHub default branch for dual-branch repositories; promote `devel` into `main` strictly by merge commit (never squash), and sync `main` back into `devel` via PR without force pushes.
* Pin 100% of third-party GitHub Actions to 40-character commit SHAs (`# ratchet:<owner>/<action>@vX.Y.Z`) and declare top-level `permissions: {}` plus `persist-credentials: false` on every `actions/checkout` step. Never use `pull_request_target`, `issue_comment` code execution, or inline `${{ github.event.* }}` / `${{ github.head_ref }}` / `${{ secrets.* }}` inside `run:` blocks.
* Report SLSA v1.2 claims honestly: in-repo `actions/attest-build-provenance` achieves Build Level 2 (Build Level 3 requires the optional `slsa-framework/actions@v0.2.3` watcher or an isolated reusable workflow), and Source Track remains formally Level 0 until a Source VSA issuer is enabled.

## Interactive Q&A decision tree

Walk through these four steps with the user before mutating local files or GitHub settings. Skip questions already answered by the user's prompt or explicit CLI flags.

### Step 1: Identity discovery

Run live discovery commands rather than guessing an owner:

```bash
gh api user --jq '.login'
gh org list
```

Determine `<OWNER>` and `<CODEOWNER>` in this order:

1. Use explicit `--owner` and `--codeowner` flags if supplied.
2. Check `$GITHUB_DEFAULT_OWNER` if set in the environment.
3. If `gh org list` returns one or more organizations, ask the user whether to target an organization (`<ORG>`) or their personal account (`<USER>`).
4. Default `<CODEOWNER>` to the authenticated `gh` user unless the user specifies another handle or `@<ORG>/<TEAM>` with explicit write access.

### Step 2: Mode selection

Ask the user which provisioning mode applies:

* Mode 1 (Greenfield dual-branch repository): initializes a new Git repository with `main` and `devel` (default branch on GitHub), core `.github/` governance files, dual-track `release-please` configs and workflows, SSH origin, Rulesets, Actions permissions, and `beta-release` / `production-release` Environments via [`./scripts/init_repo.sh`](./scripts/init_repo.sh).
* Mode 2 (Existing repository retrofit and security audit): audits an existing clone, converts HTTPS origin to SSH, creates missing `devel` branch, installs missing `.github/` governance and dual-track workflows without overwriting customized files (unless `--force`), checks SHA pinning, and optionally applies live GitHub security settings via [`./scripts/retrofit_repo.sh`](./scripts/retrofit_repo.sh).
* Mode 3 (Account-level `.github` or `.github-private` repository): provisions either a strictly `public` `<OWNER>/.github` repository (default community health files, `profile/README.md`, `workflow-templates/`, `agents/`) or a strictly `private` `<ORG>/.github-private` repository (member-only `profile/README.md`, internal `agents/`; `internal` visibility is rejected for member-only profiles) via [`./scripts/init_org_dot_github.sh`](./scripts/init_org_dot_github.sh).

### Step 3: Feature selection

Confirm which `.github/` templates to include (details in [`./references/dot-github-catalog.md`](./references/dot-github-catalog.md)):

* Core set (installed by default in Modes 1 and 2): `CODEOWNERS`, `SECURITY.md`, `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `SUPPORT.md`, `PULL_REQUEST_TEMPLATE.md`, `ISSUE_TEMPLATE/` (`config.yml`, `bug_report.yml`, `feature_request.yml`), `dependabot.yml`, `release.yml`, `copilot-instructions.md`, four core workflows (`enforce-main-source-branch.yml`, `release-beta.yml`, `release-production.yml`, `security-audit.yml`), and dual-track `release-please` JSON files.
* Optional templates (enabled via `--include-optional-templates` or interactive prompt): `ACCESSIBILITY.md`, `FUNDING.yml`, `VULNERABILITY_REPORT.yml`, `secret_scanning.yml`, and the optional SLSA Build L3 watcher workflow (`slsa-l3-watcher.yml`).

### Step 4: Token, signing, and plan preflight

Confirm three operational choices before calling GitHub APIs:

1. Release authentication: choose between the hardened GitHub App default and the opt-in `GITHUB_TOKEN` PR-creation mode:
   * Hardened default (`can_approve_pull_request_reviews: false`): blocks `GITHUB_TOKEN` from both creating and approving pull requests, even when a workflow declares `pull-requests: write`, so `release-please` fails with HTTP 403 unless a GitHub App is configured. Recommend creating a least-privilege GitHub App with `Contents: Read and write`, `Issues: Read and write` (for `autorelease: pending` and `autorelease: tagged` labels), and `Pull requests: Read and write`, then storing `RELEASE_PLEASE_APP_CLIENT_ID` (variable) and `RELEASE_PLEASE_APP_PRIVATE_KEY` (secret). The App opens release PRs as a `Bot` account and triggers required CI checks automatically.
   * Opt-in `GITHUB_TOKEN` mode (`--allow-actions-pr-creation`): pass `--allow-actions-pr-creation` to `init_repo.sh`, `retrofit_repo.sh`, `configure_github_security.sh`, and `verify_security.sh` to set `can_approve_pull_request_reviews: true` while keeping `default_workflow_permissions: "read"` and `require_code_owner_review: true` as the approval guard. If an organization policy locks `can_approve_pull_request_reviews: false`, repo-level API updates return HTTP 409 and an organization admin must enable it in org Actions settings or use a GitHub App. Because of GitHub's recursion guard, `GITHUB_TOKEN`-created PRs do not auto-trigger `pull_request` workflows and require a manual close/reopen or commit push for required checks to run.
   * Personal access tokens: avoid user PATs; they open PRs as `User` instead of `Bot` and are rejected on `main` by `enforce-main-source-branch.yml`.
2. Commit signature preflight: check `git config --get commit.gpgsign` before enabling `required_signatures` in Rulesets. Because GitHub evaluates every head-branch commit on PR mergeability, unsigned head commits block even squash merges. Pass `--require-signatures` only when GPG or SSH signing is active locally; otherwise pass `--no-require-signatures`.
3. Visibility and plan gate: warn the user if targeting a `private` repository on GitHub Free, where repository Rulesets return `403 Forbidden` and private-repo Environment required reviewers require GitHub Enterprise (see [`./references/api-schemas-and-walkthrough.md`](./references/api-schemas-and-walkthrough.md)).

## Mandatory upstream sync and branching workflow

Always run [`./scripts/sync_upstream.sh`](./scripts/sync_upstream.sh) before creating branches or editing code.

Note on Git reflogs: `git reflog` is local-only per the Git wire protocol and is preserved locally in your clone, while `git fetch --all --prune --tags` retrieves all remote branches, tags, and refs.

* Starting new work: run `./scripts/start_epic.sh <name>` (which runs `sync_upstream.sh` first unless `--no-sync` is passed) to cut `epic/<slug>`, `feat/<slug>`, or `fix/<slug>` directly from synced `devel`.
* After a production release on `main`: never force-rebase `devel` onto `main` (doing so orphans beta tags, breaks `release-please` SHA lookup, and violates SLSA v1.2 Source L2 immutable history). Run `./scripts/sync_upstream.sh --post-release-sync` to open a clean merge-commit PR syncing `main` and `.release-please-manifest-beta.json` back into `devel`.

## Bundled scripts

All scripts use pure Bash (`set -euo pipefail`) with only `bash`, `git`, `gh`, `jq`, and `ratchet`.

* [`./scripts/init_repo.sh`](./scripts/init_repo.sh): Mode 1 greenfield dual-branch repository setup.
  ```bash
  ./scripts/init_repo.sh [--dir PATH] [--owner OWNER] [--repo REPO] [--visibility public|private] [--codeowner USER] [--release-type TYPE] [--initial-version VER] [--require-signatures|--no-require-signatures] [--allow-actions-pr-creation] [--include-optional-templates] [--skip-remote] [--non-interactive]
  ```
* [`./scripts/retrofit_repo.sh`](./scripts/retrofit_repo.sh): Mode 2 existing repository retrofit and audit.
  ```bash
  ./scripts/retrofit_repo.sh [--dir PATH] [--codeowner USER] [--apply-github-settings] [--require-signatures|--no-require-signatures] [--allow-actions-pr-creation] [--force] [--non-interactive]
  ```
* [`./scripts/init_org_dot_github.sh`](./scripts/init_org_dot_github.sh): Mode 3 organization or personal `.github` / `.github-private` setup.
  ```bash
  ./scripts/init_org_dot_github.sh [--dir PATH] [--owner OWNER] [--mode public|private] [--codeowner USER] [--visibility public|private] [--skip-remote] [--non-interactive]
  ```
* [`./scripts/sync_upstream.sh`](./scripts/sync_upstream.sh): mandatory clean-tree upstream sync and force-push-free post-release back-merge.
  ```bash
  ./scripts/sync_upstream.sh [--dir PATH] [--post-release-sync] [--dry-run]
  ```
* [`./scripts/start_epic.sh`](./scripts/start_epic.sh): sync upstream and create a kebab-case branch from `devel`.
  ```bash
  ./scripts/start_epic.sh <name> [--prefix epic|feat|fix] [--dir PATH] [--no-sync]
  ```
* [`./scripts/pin_actions.sh`](./scripts/pin_actions.sh): install checksum-verified `ratchet` `v0.12.0` and run `ratchet lint` / `pin` / `update` from repo root.
  ```bash
  ./scripts/pin_actions.sh [--dir PATH] [--check|--pin|--update|--install]
  ```
* [`./scripts/configure_github_security.sh`](./scripts/configure_github_security.sh): idempotently apply Actions permissions, visibility-aware Fork PR policies, `protect-main` / `protect-devel` / `protect-release-tags` Rulesets, and `beta-release` / `production-release` Environments.
  ```bash
  ./scripts/configure_github_security.sh [--dir PATH] [--owner OWNER] [--repo REPO] [--codeowner USER] [--require-signatures|--no-require-signatures] [--strict-no-bypass] [--allow-actions-pr-creation]
  ```
* [`./scripts/verify_security.sh`](./scripts/verify_security.sh): fail-closed 8-point offline and online security auditor.
  ```bash
  ./scripts/verify_security.sh [--dir PATH] [--offline] [--owner OWNER] [--repo REPO] [--codeowner USER] [--allow-solo-bypass] [--allow-actions-pr-creation] [--json]
  ```

## Detailed references

Read the targeted reference document when you need exact schemas, proofs, or walkthrough steps:

* [`./references/dot-github-catalog.md`](./references/dot-github-catalog.md): complete Link 0 to Depth 2 `.github/` file catalog, inheritance precedence, `.github` versus `.github-private` rules, and template mapping.
* [`./references/architecture-and-rebase.md`](./references/architecture-and-rebase.md): dual-branch `devel` -> `main` topology, `release-please` `v17.13.1` / `v5.0.4` prerelease proofs, post-release back-merge mechanics, `enforce-main-source-branch`, and GitHub App token design.
* [`./references/security-lab-and-slsa-v1.2.md`](./references/security-lab-and-slsa-v1.2.md): all four GitHub Security Lab guides, verified 40-char commit SHAs, `ratchet` `v0.12.0` SHA-512 sums and CLI caveats, December 2026 SLSA archival updates, and honest SLSA v1.2 Build and Source Track mappings.
* [`./references/api-schemas-and-walkthrough.md`](./references/api-schemas-and-walkthrough.md): exact GitHub REST API payloads for Rulesets (`integration_id: 15368`), Actions permissions, Environments, Free-versus-paid plan gates, and the five-part end-to-end walkthrough.
