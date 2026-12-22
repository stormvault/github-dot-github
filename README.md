# `/github-dot-github` Antigravity skill

![/github-dot-github Antigravity skill](.github/banner.svg)

`/github-dot-github` provisions, retrofits, and audits GitHub repository `.github/` directories, account-level `.github` and `.github-private` repositories, and dual-branch (`devel` -> `main`) `release-please` CI/CD pipelines hardened against all four GitHub Security Lab guides with 40-character commit SHA pinning (`sethvargo/ratchet`) and SLSA v1.2 Build and Source Track controls.

All scripts and templates resolve GitHub account and organization identities at runtime via `gh`, `git`, `$GITHUB_DEFAULT_OWNER`, or interactive prompts without hardcoded usernames or organization names.

## Prerequisites

* `bash` (4+), `git` (with SSH authentication configured for `github.com`)
* `gh` CLI (authenticated via `gh auth login`, with native `gh attestation verify` support)
* `jq`
* `sethvargo/ratchet` `v0.12.0` (installable deterministically via `./scripts/pin_actions.sh --install`)

## Installation

Clone or place this skill directory on disk and symlink it into Antigravity's global skills folder:

```bash
mkdir -p ~/.gemini/config/skills
ln -s /path/to/this/skill ~/.gemini/config/skills/github-dot-github
```

Install the checksum-verified `ratchet` `v0.12.0` binary into `~/.local/bin/ratchet`:

```bash
~/.gemini/config/skills/github-dot-github/scripts/pin_actions.sh --install
```

## Directory structure

```text
.
├── LICENSE
├── README.md
├── SKILL.md
├── references
│   ├── api-schemas-and-walkthrough.md
│   ├── architecture-and-rebase.md
│   ├── dot-github-catalog.md
│   └── security-lab-and-slsa-v1.2.md
├── scripts
│   ├── configure_github_security.sh
│   ├── init_org_dot_github.sh
│   ├── init_repo.sh
│   ├── lib
│   │   └── common.sh
│   ├── pin_actions.sh
│   ├── retrofit_repo.sh
│   ├── start_epic.sh
│   ├── sync_upstream.sh
│   └── verify_security.sh
├── templates
│   ├── org
│   │   ├── dot-github
│   │   │   ├── CODE_OF_CONDUCT.md.tmpl
│   │   │   ├── CONTRIBUTING.md.tmpl
│   │   │   ├── FUNDING.yml.tmpl
│   │   │   ├── ISSUE_TEMPLATE
│   │   │   │   ├── bug_report.yml.tmpl
│   │   │   │   └── config.yml.tmpl
│   │   │   ├── PULL_REQUEST_TEMPLATE.md.tmpl
│   │   │   ├── SECURITY.md.tmpl
│   │   │   ├── SUPPORT.md.tmpl
│   │   │   ├── agents
│   │   │   │   └── security-auditor.md.tmpl
│   │   │   ├── profile
│   │   │   │   └── README.md.tmpl
│   │   │   └── workflow-templates
│   │   │       ├── hardened-ci.properties.json
│   │   │       └── hardened-ci.yml
│   │   └── dot-github-private
│   │       ├── agents
│   │       │   └── internal-auditor.md.tmpl
│   │       └── profile
│   │           └── README.md.tmpl
│   └── repo
│       ├── .github
│       │   ├── ACCESSIBILITY.md.tmpl
│       │   ├── CODEOWNERS.tmpl
│       │   ├── CODE_OF_CONDUCT.md.tmpl
│       │   ├── CONTRIBUTING.md.tmpl
│       │   ├── FUNDING.yml.tmpl
│       │   ├── ISSUE_TEMPLATE
│       │   │   ├── bug_report.yml.tmpl
│       │   │   ├── config.yml.tmpl
│       │   │   └── feature_request.yml.tmpl
│       │   ├── PULL_REQUEST_TEMPLATE.md.tmpl
│       │   ├── SECURITY.md.tmpl
│       │   ├── SUPPORT.md.tmpl
│       │   ├── VULNERABILITY_REPORT.yml.tmpl
│       │   ├── copilot-instructions.md.tmpl
│       │   ├── dependabot.yml.tmpl
│       │   ├── release.yml.tmpl
│       │   ├── secret_scanning.yml.tmpl
│       │   └── workflows
│       │       ├── enforce-main-source-branch.yml
│       │       ├── release-beta.yml
│       │       ├── release-production.yml
│       │       ├── security-audit.yml
│       │       └── slsa-l3-watcher.yml.tmpl
│       ├── .release-please-manifest-beta.json
│       ├── .release-please-manifest.json
│       ├── release-please-config-beta.json
│       └── release-please-config.json
└── tests
    └── run_tests.sh
```

## Verified 40-character action commit SHAs

All SHAs below were dereferenced and verified live against the GitHub API on 2026-12-18 (see [`./references/security-lab-and-slsa-v1.2.md`](./references/security-lab-and-slsa-v1.2.md) for timestamps, tag types, and `ratchet` SHA-512 checksums):

| Action or repository | Tag | Exact 40-char commit SHA | Role |
| --- | --- | --- | --- |
| `actions/checkout` | `v7.0.1` | `3d3c42e5aac5ba805825da76410c181273ba90b1` | Repository checkout (`persist-credentials: false`) |
| `actions/create-github-app-token` | `v3.5.0` | `acaece7d8da19e4b5d04e168913c70a76932682e` | Scoped short-lived GitHub App installation token |
| `googleapis/release-please-action` | `v5.0.4` | `27f1e904f8f8f51ba798e71484ab92895a74d0dc` | Dual-track beta and stable releases (Node 24; `release-please ^17.13.1`) |
| `googleapis/release-please-action` | `v4.4.1` | `5c625bfb5d1ff62eadeeb3772007f7f66fdcf071` | Legacy Node 20 v4 reference |
| `actions/upload-artifact` | `v7.0.2` | `cf430e030ddbb5b0abf93d22962f4752f3646cd9` | Build artifact handoff from `build-artifact` |
| `actions/download-artifact` | `v8.0.2` | `9000827ccba6bdab643e8b6fd33ac0654aef8333` | Digest-verified download into `${{ runner.temp }}` |
| `actions/attest-build-provenance` | `v4.2.2` | `4d101475d8b20a2381f78447822ac1eab6504dd8` | GitHub Artifact Attestations wrapper (Build L2 default) |
| `actions/attest` | `v4.2.2` | `1e69f48acb82d1966a394da916b4c1698aa569d6` | Underlying GitHub-native attestation action |
| `sethvargo/ratchet` | `v0.12.0` | `9ca118155b0f79464185703a50da367e111107cd` | Workflow SHA pinning and `ratchet lint` enforcement |
| `slsa-framework/actions` | `v0.2.3` | `319b4deaa17afa912337a6f797b78fbe611eaf0a` | Optional SLSA v1.2 Build L3 watcher and Source Track workflows |
| `slsa-framework/verifier` | `v0.1.3` | `0b91f72dbec0db17175611b52835177be1f156bb` | Active `slsa-verifier` replacement (`build`/`source`/`vsa`) |

Note: `slsa-framework/slsa-github-generator` (`v2.1.0`, `f7dd8c54c2067bafc12ca7a55595d5ee9b75204a`) and `slsa-framework/slsa-verifier` (`v2.7.1`, `ea584f4502babc6f60d9bc799dbbb13c1caa9ee6`) were archived on 2026-12-02.

## Quickstart across all three modes

### Mode 1: Greenfield dual-branch repository (`devel` -> `main`)

```bash
./scripts/init_repo.sh \
  --dir /path/to/<REPO> \
  --owner <OWNER> \
  --repo <REPO> \
  --visibility public \
  --codeowner <CODEOWNER>
```

Add `--include-optional-templates` for `ACCESSIBILITY.md`, `FUNDING.yml`, `VULNERABILITY_REPORT.yml`, `secret_scanning.yml`, and `slsa-l3-watcher.yml`, `--allow-actions-pr-creation` to opt into `GITHUB_TOKEN` PR creation without a GitHub App (see [Release authentication](#release-authentication)), or `--skip-remote` for local-only staging.

### Mode 2: Retrofit and audit an existing repository

```bash
./scripts/retrofit_repo.sh \
  --dir /path/to/<EXISTING_REPO> \
  --codeowner <CODEOWNER> \
  --apply-github-settings

./scripts/verify_security.sh --dir /path/to/<EXISTING_REPO>
```

Pass `--allow-actions-pr-creation` to `retrofit_repo.sh`, `configure_github_security.sh`, and `verify_security.sh` when intentionally running `release-please` with `GITHUB_TOKEN` instead of a GitHub App.

### Release authentication

By default, provisioning scripts set `can_approve_pull_request_reviews: false`, which blocks `GITHUB_TOKEN` from both creating and approving pull requests (even when a workflow declares `pull-requests: write`). Without a GitHub App, `release-please` fails with HTTP 403 when opening a release PR:

* Recommended hardened default: create a least-privilege GitHub App with repository permissions `Contents: Read and write`, `Issues: Read and write` (for `autorelease: pending` and `autorelease: tagged` labels), and `Pull requests: Read and write`, install it on `<OWNER>/<REPO>`, and store `RELEASE_PLEASE_APP_CLIENT_ID` (variable) and `RELEASE_PLEASE_APP_PRIVATE_KEY` (secret). Release PRs open as a `Bot` account and trigger required CI checks automatically.
* Opt-in `GITHUB_TOKEN` mode (`--allow-actions-pr-creation`): supported on `init_repo.sh`, `retrofit_repo.sh`, `configure_github_security.sh`, and `verify_security.sh`. Sets `can_approve_pull_request_reviews: true` while keeping `default_workflow_permissions: "read"` and `require_code_owner_review: true` to guard PR approvals. If an organization policy locks `can_approve_pull_request_reviews: false`, repo-level API updates return HTTP 409 and an organization admin must enable it in org Actions settings or use a GitHub App. Because of GitHub's `GITHUB_TOKEN` recursion guard, `GITHUB_TOKEN`-created PRs do not auto-trigger `pull_request` workflows (`workflow-security-audit`, `enforce-main-source-branch`), so a maintainer must close and reopen the release PR or push a commit to run required checks.
* Personal access tokens (PATs) are discouraged and fail `enforce-main-source-branch.yml` on `main` because PAT-opened PRs have `PR_USER_TYPE == "User"` rather than `"Bot"`.

### Mode 3: Provision account-level `.github` or `.github-private`

Public default community health, profile README, starter workflow templates, and Copilot agents (`<OWNER>/.github`, must be `public`):

```bash
./scripts/init_org_dot_github.sh \
  --dir /path/to/dot-github \
  --owner <OWNER> \
  --mode public \
  --visibility public \
  --codeowner <CODEOWNER>
```

Member-only organization profile and internal agents (`<ORG>/.github-private`, must be `private`):

```bash
./scripts/init_org_dot_github.sh \
  --dir /path/to/dot-github-private \
  --owner <ORG> \
  --mode private \
  --visibility private \
  --codeowner <CODEOWNER>
```

### Daily development and release sync

```bash
# Sync remote refs and fast-forward main and devel
./scripts/sync_upstream.sh --dir /path/to/<REPO>

# Create a branch strictly from synced devel
./scripts/start_epic.sh "Add audit report" --prefix feat --dir /path/to/<REPO>

# After a production release on main, sync main and beta manifest back to devel via PR
./scripts/sync_upstream.sh --dir /path/to/<REPO> --post-release-sync

# Run the offline skill test suite
./tests/run_tests.sh
```

## Documentation

* Skill instructions and interactive decision tree: [`SKILL.md`](./SKILL.md)
* Link 0 to Depth 2 `.github/` catalog: [`references/dot-github-catalog.md`](./references/dot-github-catalog.md)
* Dual-branch topology, `release-please` proofs, and post-release sync: [`references/architecture-and-rebase.md`](./references/architecture-and-rebase.md)
* GitHub Security Lab compliance, `ratchet` pinning, and SLSA v1.2: [`references/security-lab-and-slsa-v1.2.md`](./references/security-lab-and-slsa-v1.2.md)
* GitHub REST API schemas and end-to-end walkthrough: [`references/api-schemas-and-walkthrough.md`](./references/api-schemas-and-walkthrough.md)
