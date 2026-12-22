# GitHub REST API schemas and end-to-end walkthrough

This reference specifies the verified GitHub REST API payloads applied by `./scripts/configure_github_security.sh`, the token scope and plan-tier constraints, and a five-part walkthrough covering greenfield setup through verified production release.

All REST requests use standard headers (`gh api` sends these by default):

* `Accept: application/vnd.github+json`
* `X-GitHub-Api-Version: 2022-11-28`

## Token scopes matrix

| Token type | Required permissions for repository APIs | Required permissions for org-level APIs | Pushing `.github/workflows/*.yml` |
| --- | --- | --- | --- |
| Classic OAuth / PAT | `repo` (covers Rulesets, repo Actions permissions, repo Fork PR approval, Environments, and Deployment Branch Policies) | `admin:org` (only for `/orgs/{org}/actions/permissions/*`) | `workflow` over HTTPS; not required when pushing over SSH (`git@github.com:...`) |
| Fine-grained PAT | Repository `Administration: write` | Organization `Administration: write` | Repository `Contents: write` and `Workflows: write` |

## Repository Rulesets API

Endpoints:

* List existing rulesets: `GET /repos/{owner}/{repo}/rulesets` -> `200 OK`
* Create ruleset: `POST /repos/{owner}/{repo}/rulesets` -> `201 Created` (`403` on private repositories under GitHub Free; `422` on schema validation errors)
* Update ruleset (idempotent): `PUT /repos/{owner}/{repo}/rulesets/{ruleset_id}` -> `200 OK`

Schema constraints verified against GitHub docs and live `gh api`:

* `target`: `"branch"`, `"tag"`, or `"push"` (default `"branch"`). Use explicit refs `["refs/heads/main"]`, `["refs/heads/devel"]`, and `["refs/tags/v*"]` (GitHub also supports `"~DEFAULT_BRANCH"` and `"~ALL"`).
* `enforcement`: `"active"`, `"disabled"`, or `"evaluate"` (`"evaluate"` requires GitHub Enterprise).
* `bypass_actors`: `actor_type` must be `"Integration"`, `"OrganizationAdmin"`, `"RepositoryRole"`, `"Team"`, `"DeployKey"`, or `"User"`. Built-in `RepositoryRole` IDs are `2` (Maintain), `4` (Write), and `5` (Admin). `actor_id` is ignored for `OrganizationAdmin` (unavailable on personal repositories) and must be `null` for `DeployKey`. `bypass_mode` accepts `"always"`, `"pull_request"` (branch rulesets only, invalid for `DeployKey`), or `"exempt"`. Pass `--strict-no-bypass` to `./scripts/configure_github_security.sh` to send `"bypass_actors": []`.
* `pull_request.parameters`: required keys are `required_approving_review_count` (0 to 10), `dismiss_stale_reviews_on_push`, `require_code_owner_review`, `require_last_push_approval`, and `required_review_thread_resolution`. Optional `allowed_merge_methods` accepts `"merge"`, `"squash"`, and `"rebase"`.
* `required_status_checks.parameters`: `integration_id: 15368` binds the check strictly to GitHub Actions (verified live via `gh api apps/github-actions`), blocking status spoofing from arbitrary write tokens.
* `required_signatures` gotcha: GitHub checks every commit introduced from the PR head branch via a test merge commit. Unsigned commits on a head branch block even squash merges despite GitHub signing the final squash commit. Include `{ "type": "required_signatures" }` only when local GPG or SSH commit signing is configured (`--require-signatures`).

### `protect-main` payload

```json
{
  "name": "protect-main",
  "target": "branch",
  "enforcement": "active",
  "conditions": {
    "ref_name": {
      "include": ["refs/heads/main"],
      "exclude": []
    }
  },
  "bypass_actors": [
    {
      "actor_id": 5,
      "actor_type": "RepositoryRole",
      "bypass_mode": "always"
    }
  ],
  "rules": [
    { "type": "deletion" },
    { "type": "non_fast_forward" },
    { "type": "required_signatures" },
    {
      "type": "pull_request",
      "parameters": {
        "required_approving_review_count": 1,
        "dismiss_stale_reviews_on_push": true,
        "require_code_owner_review": true,
        "require_last_push_approval": false,
        "required_review_thread_resolution": true,
        "allowed_merge_methods": ["merge", "squash"]
      }
    },
    {
      "type": "required_status_checks",
      "parameters": {
        "strict_required_status_checks_policy": true,
        "do_not_enforce_on_create": false,
        "required_status_checks": [
          {
            "context": "enforce-main-source-branch",
            "integration_id": 15368
          },
          {
            "context": "workflow-security-audit",
            "integration_id": 15368
          }
        ]
      }
    }
  ]
}
```

### `protect-devel` payload

```json
{
  "name": "protect-devel",
  "target": "branch",
  "enforcement": "active",
  "conditions": {
    "ref_name": {
      "include": ["refs/heads/devel"],
      "exclude": []
    }
  },
  "bypass_actors": [
    {
      "actor_id": 5,
      "actor_type": "RepositoryRole",
      "bypass_mode": "always"
    }
  ],
  "rules": [
    { "type": "deletion" },
    { "type": "non_fast_forward" },
    { "type": "required_signatures" },
    {
      "type": "pull_request",
      "parameters": {
        "required_approving_review_count": 1,
        "dismiss_stale_reviews_on_push": true,
        "require_code_owner_review": true,
        "require_last_push_approval": false,
        "required_review_thread_resolution": true,
        "allowed_merge_methods": ["squash", "merge", "rebase"]
      }
    },
    {
      "type": "required_status_checks",
      "parameters": {
        "strict_required_status_checks_policy": true,
        "do_not_enforce_on_create": false,
        "required_status_checks": [
          {
            "context": "workflow-security-audit",
            "integration_id": 15368
          }
        ]
      }
    }
  ]
}
```

### `protect-release-tags` payload

```json
{
  "name": "protect-release-tags",
  "target": "tag",
  "enforcement": "active",
  "conditions": {
    "ref_name": {
      "include": ["refs/tags/v*"],
      "exclude": []
    }
  },
  "bypass_actors": [
    {
      "actor_id": 5,
      "actor_type": "RepositoryRole",
      "bypass_mode": "always"
    }
  ],
  "rules": [
    { "type": "deletion" },
    { "type": "update" }
  ]
}
```

## GitHub Actions permissions API

### General Actions permissions (`sha_pinning_required`)

* `GET /repos/{owner}/{repo}/actions/permissions` -> `200 OK`
* `PUT /repos/{owner}/{repo}/actions/permissions` -> `204 No Content`

```json
{
  "enabled": true,
  "allowed_actions": "all",
  "sha_pinning_required": true
}
```

(`allowed_actions` accepts `"all"`, `"local_only"`, or `"selected"`.)

### Default workflow token permissions

* `GET /repos/{owner}/{repo}/actions/permissions/workflow` -> `200 OK`
* `PUT /repos/{owner}/{repo}/actions/permissions/workflow` -> `204 No Content` (`409 Conflict` if locked at the organization level)

Hardened default payload:

```json
{
  "default_workflow_permissions": "read",
  "can_approve_pull_request_reviews": false
}
```

Dual-effect and opt-in notes:

* GitHub's single `can_approve_pull_request_reviews` boolean ("Allow GitHub Actions to create and approve pull requests") controls both PR creation and PR review approval for `GITHUB_TOKEN`. Under the hardened default (`false`), `release-please` fails with HTTP 403 when creating PRs via `GITHUB_TOKEN` even when the workflow grants `pull-requests: write`. Configure a scoped GitHub App (`Contents`, `Issues`, and `Pull requests: Read and write`) so `release-please` opens PRs as a `Bot` and triggers required checks automatically.
* Opt-in `GITHUB_TOKEN` PR creation (`--allow-actions-pr-creation`): pass `--allow-actions-pr-creation` to `./scripts/init_repo.sh`, `./scripts/retrofit_repo.sh`, or `./scripts/configure_github_security.sh` to keep `"default_workflow_permissions": "read"` while sending `"can_approve_pull_request_reviews": true`. Pass the matching `--allow-actions-pr-creation` flag to `./scripts/verify_security.sh` (analogous to `--allow-solo-bypass`) so Check `7.1` accepts `can_approve_pull_request_reviews: true` while still rejecting `"default_workflow_permissions": "write"`.
* Organization-level lock: if an organization locks `can_approve_pull_request_reviews: false`, repo-level `PUT /repos/{owner}/{repo}/actions/permissions/workflow` returns `409 Conflict`. An organization administrator must either enable it in organization Actions settings (`PUT /orgs/{org}/actions/permissions/workflow`) or install a scoped GitHub App.
* Compensating guard and recursion caveat: when `can_approve_pull_request_reviews: true` is opted into, `protect-main` and `protect-devel` keep `require_code_owner_review: true` (`* @<CODEOWNER>`), so `github-actions[bot]` cannot satisfy required CODEOWNER approval. However, due to GitHub's `GITHUB_TOKEN` recursion guard, `GITHUB_TOKEN`-created PRs do not auto-trigger `pull_request` workflows (`workflow-security-audit`, `enforce-main-source-branch`), requiring a maintainer to close and reopen the PR or push a commit for required checks to run.

### Fork PR workflow approval (strict public versus private split)

GitHub uses different endpoints depending on repository visibility (`gh api repos/{owner}/{repo} --jq '.private'`). Calling the public endpoint on a private repository returns `422 Validation Failed: "Fork PR approval is not allowed for private repositories."`.

Public repository (`private == false`):

* `GET/PUT /repos/{owner}/{repo}/actions/permissions/fork-pr-contributor-approval` -> `204 No Content`

```json
{
  "approval_policy": "all_external_contributors"
}
```

Allowed values: `"first_time_contributors_new_to_github"`, `"first_time_contributors"`, `"all_external_contributors"`.

Private repository (`private == true`):

* `GET/PUT /repos/{owner}/{repo}/actions/permissions/fork-pr-workflows-private-repos` -> `204 No Content`

```json
{
  "run_workflows_from_fork_pull_requests": false,
  "send_write_tokens_to_workflows": false,
  "send_secrets_and_variables": false,
  "require_approval_for_fork_pr_workflows": true
}
```

Organization-level equivalents (require `admin:org` classic scope or Org `Administration: write`):

* `PUT /orgs/{org}/actions/permissions`
* `PUT /orgs/{org}/actions/permissions/workflow`
* `PUT /orgs/{org}/actions/permissions/fork-pr-contributor-approval`
* `PUT /orgs/{org}/actions/permissions/fork-pr-workflows-private-repos`

## Protected Environments and Deployment Branch Policies API

Create or update `beta-release` and `production-release` environments (`PUT /repos/{owner}/{repo}/environments/{environment_name}` -> `200 OK`; URL-encode any `/` as `%2F`):

```json
{
  "wait_timer": 0,
  "prevent_self_review": false,
  "reviewers": [
    {
      "type": "User",
      "id": 123456
    }
  ],
  "deployment_branch_policy": {
    "protected_branches": false,
    "custom_branch_policies": true
  }
}
```

Notes:

* Resolve the reviewer integer `id` at runtime via `gh api "users/<CODEOWNER>" --jq '.id'` (never hardcode user IDs). Up to 6 reviewers (`"User"` or `"Team"`, with at least read access) are supported. Use `"prevent_self_review": false` for solo-maintainer repositories and `true` when two or more maintainers exist.
* `protected_branches` and `custom_branch_policies` are both required booleans and must be logical opposites (`422` if equal). Set `"deployment_branch_policy": null` only if allowing all branches.

Bind each environment strictly to its branch (`POST /repos/{owner}/{repo}/environments/{environment_name}/deployment-branch-policies` -> `200 OK`):

* Prerequisite: the environment must already have `custom_branch_policies: true` (else `404`).
* Idempotency: `POST` returns `303 See Other` when an identical policy already exists. List policies first via `GET /repos/{owner}/{repo}/environments/{environment_name}/deployment-branch-policies` and skip creation if the target branch is already registered.
* `beta-release` payload: `{"name": "devel", "type": "branch"}`
* `production-release` payload: `{"name": "main", "type": "branch"}`

## GitHub plan gate matrix

| Feature | Public repository | Private or internal repository |
| --- | --- | --- |
| Repository Rulesets (`protect-main`, `protect-devel`, `protect-release-tags`) | GitHub Free and all paid plans | GitHub Pro, Team, or Enterprise (GitHub Free returns `403`) |
| Organization-wide Rulesets | GitHub Team or Enterprise | GitHub Team or Enterprise |
| Ruleset `enforcement: "evaluate"` | GitHub Enterprise | GitHub Enterprise |
| Environments, secrets, and deployment branch policies | GitHub Free and all paid plans | GitHub Pro, Team, or Enterprise |
| Environment required reviewers and wait timers | GitHub Free and all paid plans | GitHub Enterprise |
| Actions permissions (`sha_pinning_required`, workflow defaults, visibility-appropriate Fork PR endpoint) | GitHub Free and all paid plans | GitHub Free and all paid plans |
| GitHub Artifact Attestations (`actions/attest` / `actions/attest-build-provenance`) | GitHub Free and all paid plans | GitHub Enterprise Cloud (not supported on GHES) |

## Five-part end-to-end walkthrough

All commands below use placeholders (`<OWNER>`, `<REPO>`, `<CODEOWNER>`, `<SKILL_DIR>`). Resolve your own account and organization values at runtime via `gh api user --jq '.login'` and `gh org list`.

### Part (a): Greenfield repository initialization

Install `ratchet` `v0.12.0` if not already on `PATH`, then initialize a new dual-branch repository with hardened governance, SSH remote, `devel` default branch, Rulesets, Actions permissions, and Environments:

```bash
<SKILL_DIR>/scripts/pin_actions.sh --install

<SKILL_DIR>/scripts/init_repo.sh \
  --dir ./<REPO> \
  --owner <OWNER> \
  --repo <REPO> \
  --visibility public \
  --codeowner <CODEOWNER> \
  --release-type simple \
  --initial-version 0.1.0 \
  --require-signatures
```

(Pass `--no-require-signatures` if local GPG or SSH commit signing is not yet configured.)

Required under the hardened default (`can_approve_pull_request_reviews: false`): create a least-privilege GitHub App with repository permissions `Contents: Read and write`, `Issues: Read and write` (for `autorelease: pending` and `autorelease: tagged` labels), and `Pull requests: Read and write` (never `Workflows: write`), install it on `<OWNER>/<REPO>`, and store its Client ID and private key:

```bash
gh variable set RELEASE_PLEASE_APP_CLIENT_ID --repo <OWNER>/<REPO> --body "<APP_CLIENT_ID>"
gh secret set RELEASE_PLEASE_APP_PRIVATE_KEY --repo <OWNER>/<REPO> < /path/to/app-private-key.pem
```

Without a GitHub App, `release-please` fails with HTTP 403 on PR creation under `can_approve_pull_request_reviews: false`. If you intentionally run without a GitHub App, pass `--allow-actions-pr-creation` to `init_repo.sh` (or `configure_github_security.sh`) and `verify_security.sh` to enable `can_approve_pull_request_reviews: true` (subject to organization Actions policy, where an org lock returns HTTP 409, and noting that `GITHUB_TOKEN`-created PRs do not auto-trigger `pull_request` checks due to GitHub's recursion guard). Do not substitute a user PAT: `enforce-main-source-branch.yml` rejects non-`Bot` PRs (`PR_USER_TYPE == "User"`) on `main`.

### Part (b): Mandatory upstream sync and cutting an epic branch off `devel`

Before starting any new work, synchronize remote refs and fast-forward both protected branches, then branch cleanly from `devel` HEAD:

```bash
cd ./<REPO>
<SKILL_DIR>/scripts/sync_upstream.sh
<SKILL_DIR>/scripts/start_epic.sh "Add token verifier" --prefix epic
```

`start_epic.sh` invokes `sync_upstream.sh` automatically (skip with `--no-sync`), converts `"Add token verifier"` into `epic/add-token-verifier`, and creates the branch directly off freshly synced `devel`. Local `git reflog` remains intact while `git fetch --all --prune --tags` pulls all remote branches, tags, and refs.

### Part (c): Merging to `devel` to cut `<version>-beta.1`

Commit using Conventional Commits (such as `feat: add token verifier`), push over SSH, and open a PR targeting `devel` (the default branch):

```bash
git add -A
git commit -m "feat: add token verifier"
git push -u origin epic/add-token-verifier
gh pr create --base devel --fill
```

1. `workflow-security-audit` runs `ratchet lint` and static Security Lab checks on the PR.
2. Once approved by `@<CODEOWNER>`, merge the PR into `devel` (squash or rebase-merge).
3. Pushing to `devel` triggers `.github/workflows/release-beta.yml` (Track 1), which opens `release-please--branches--devel` (`chore(devel): release 0.1.0-beta.1`, updating `CHANGELOG-BETA.md` and `.release-please-manifest-beta.json`). If running via `--allow-actions-pr-creation` (`GITHUB_TOKEN`) instead of a GitHub App, close and reopen the release PR (or push a commit) so `workflow-security-audit` triggers past GitHub's recursion guard.
4. Approve and merge the beta release PR. Track 1 creates tag `v0.1.0-beta.1` and GitHub Prerelease `v0.1.0-beta.1`, then executes isolated `build-artifact` and `attest-provenance` (bound to the `beta-release` Environment).

### Part (d): Promoting `devel` to `main`, production release, SLSA attestation, and post-release sync

When ready for a stable release, promote `devel` to `main` using a **merge commit** (never squash):

```bash
gh pr create --base main --head devel \
  --title "chore: promote devel to main for v0.1.0" \
  --body "Promote validated beta changes from devel to main."
```

1. Both `enforce-main-source-branch` (confirming `HEAD_REF == "devel"` in the same repository) and `workflow-security-audit` pass with `integration_id: 15368`.
2. `@<CODEOWNER>` approves and merges via **Merge Commit** (`gh pr merge --merge`).
3. Pushing to `main` triggers `.github/workflows/release-production.yml` (Track 2), which opens bot-authored `release-please--branches--main` (`chore(main): release 0.1.0`, updating `CHANGELOG.md` and `.release-please-manifest.json`). `enforce-main-source-branch` allows this PR because `HEAD_REF == "release-please--branches--main"` and `PR_USER_TYPE == "Bot"` (GitHub App bot or `github-actions[bot]`, never a user PAT). If running via `--allow-actions-pr-creation` (`GITHUB_TOKEN`), close and reopen the release PR or push a commit so required checks run.
4. Approve and merge the production release PR. Track 2 creates stable tag `v0.1.0` and GitHub Release `v0.1.0` (`make_latest: true`, `prerelease: false`), builds the deterministic archive and `SHA256SUMS` in `build-artifact`, signs provenance in `attest-provenance` (bound to `production-release`), and uploads the assets to the GitHub Release in `attach-release-assets`.
5. Run the mandatory force-push-free post-release sync back into `devel` so `.release-please-manifest-beta.json` advances to `"0.1.0"`:

```bash
<SKILL_DIR>/scripts/sync_upstream.sh --post-release-sync
```

Push the generated `chore/sync-main-to-devel-0.1.0` branch and merge its PR into `devel`. The next `fix:` or `feat:` on `devel` will bump cleanly to `0.1.1-beta.1` or `0.2.0-beta.1`.

### Part (e): Security audit and SLSA provenance verification

Run the fail-closed repository audit locally (both offline static checks and live GitHub API checks):

```bash
# Offline static audit
<SKILL_DIR>/scripts/verify_security.sh --dir . --offline

# Full online audit (static checks + live Rulesets, Actions perms, Fork PR policy, Environments)
# Pass --allow-actions-pr-creation if intentionally opted into GITHUB_TOKEN PR creation
<SKILL_DIR>/scripts/verify_security.sh --dir . --owner <OWNER> --repo <REPO> --codeowner <CODEOWNER>
```

Under the hardened default (`can_approve_pull_request_reviews: false`), online Check `7.1` passes while sub-check `7.1a` emits an advisory `WARN` if `release-please` workflows exist and neither `RELEASE_PLEASE_APP_CLIENT_ID` nor `RELEASE_PLEASE_APP_ID` is defined as a repository Actions variable (org-level variables may still satisfy it).

Download the published release archive and verify its signed SLSA provenance. Because `release-production.yml` runs on `push` to `main`, its OIDC `SourceRepositoryRef` is `refs/heads/main` (use `refs/heads/devel` when verifying `release-beta.yml`, and reserve `refs/tags/<TAG>` for tag-triggered workflows such as `slsa-l3-watcher.yml`):

```bash
gh release download v0.1.0 --repo <OWNER>/<REPO> --dir /tmp/verify-release

gh attestation verify /tmp/verify-release/<ARTIFACT_FILE> \
  --repo <OWNER>/<REPO> \
  --signer-workflow <OWNER>/<REPO>/.github/workflows/release-production.yml \
  --source-ref refs/heads/main \
  --source-digest "$(git rev-parse v0.1.0^{commit})" \
  --deny-self-hosted-runners
```
