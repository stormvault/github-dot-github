# Dual-branch architecture, `release-please` tracks, and post-release sync

This document specifies the dual-branch (`devel` -> `main`) topology, dual-manifest `release-please` configuration, post-production back-merge procedure, `enforce-main-source-branch` gate, and least-privilege GitHub App token design. All `release-please` behaviors were verified against `googleapis/release-please@v17.13.1` TypeScript source and `googleapis/release-please-action@v5.0.4`.

## Dual-branch topology overview

Every repository provisioned by `/github-dot-github` uses two long-lived protected branches, with `devel` set as the GitHub default branch:

* `devel` (default branch): active integration branch where all `epic/*`, `feat/*`, and `fix/*` pull requests land. Track 1 (`release-beta.yml`) cuts prereleases (`v<next-stable-version>-beta.<N>`) from `devel`.
* `main` (production branch): stable release branch. Only pull requests from `devel` (or bot-authored `release-please--branches--main` PRs) pass `enforce-main-source-branch`. Track 2 (`release-production.yml`) cuts stable releases (`v<version>`) from `main`.

```mermaid
flowchart LR
  Epic["epic/*, feat/*, fix/*"] -->|"PR (squash or rebase)"| Devel["devel (default branch)"]
  Devel -->|"Track 1: release-please-beta"| BetaTag["v1.3.0-beta.1, v1.3.0-beta.2"]
  Devel -->|"PR (merge commit, CODEOWNER approved)"| Main["main (production branch)"]
  Main -->|"Track 2: release-please"| ProdTag["v1.3.0 (stable + SLSA provenance)"]
  Main -->|"Post-release PR: back-merge + sync beta manifest"| Devel
```

## Dual-manifest `release-please` configs (`v17.13.1` / action `v5.0.4`)

Track 1 and Track 2 isolate state into completely separate config files, manifest files, and changelogs so the two release tracks never overwrite each other's metadata.

### Track 1: `release-please-config-beta.json` (`target-branch: devel`)

```json
{
  "$schema": "https://raw.githubusercontent.com/googleapis/release-please/main/schemas/config.json",
  "release-type": "simple",
  "versioning": "prerelease",
  "prerelease": true,
  "prerelease-type": "beta.1",
  "make-latest": false,
  "include-v-in-tag": true,
  "include-component-in-tag": false,
  "bump-minor-pre-major": true,
  "bump-patch-for-minor-pre-major": false,
  "changelog-path": "CHANGELOG-BETA.md",
  "initial-version": "0.1.0-beta.1",
  "packages": {
    ".": {}
  }
}
```

Bootstrap `.release-please-manifest-beta.json` as `{}` for a new repository, or `{".": "<current-stable-version>"}` when retrofitting an existing repository.

### Track 2: `release-please-config.json` (`target-branch: main`)

```json
{
  "$schema": "https://raw.githubusercontent.com/googleapis/release-please/main/schemas/config.json",
  "release-type": "simple",
  "versioning": "default",
  "prerelease": false,
  "make-latest": true,
  "include-v-in-tag": true,
  "include-component-in-tag": false,
  "bump-minor-pre-major": true,
  "bump-patch-for-minor-pre-major": false,
  "changelog-path": "CHANGELOG.md",
  "initial-version": "0.1.0",
  "packages": {
    ".": {}
  }
}
```

Bootstrap `.release-please-manifest.json` as `{}` for a new repository, or `{".": "<current-stable-version>"}` for an existing repository.

### Eight source-verified `release-please` gotchas

1. `"prerelease": true` is required for both version calculation and the GitHub Release flag. In `src/versioning-strategies/prerelease.ts` (lines 185 and 242 to 249), if `options.prerelease !== true`, `PrereleaseVersioningStrategy.determineReleaseType()` strips the prerelease suffix (`${major}.${minor}.${patch}`) and generates a stable version even when `"versioning": "prerelease"` and `"prerelease-type"` are set. In `src/manifest.ts` (lines 1231 to 1234), GitHub marks a release as a prerelease when `config.prerelease && (!!version.preRelease || version.major === 0)`. Track 1 must therefore set `"prerelease": true` and `"make-latest": false`, while Track 2 must keep `"prerelease": false` so `0.x.y` stable releases on `main` are not flagged as prereleases.
2. `"prerelease-type": "beta.1"` prevents unnumbered first betas. In `prerelease.ts` (lines 58 to 76, 99 to 105, 132 to 138, 163 to 169), bumping from a stable version (`version.preRelease === undefined`) sets `preRelease = this.prereleaseType` verbatim. With `"prerelease-type": "beta"`, `1.2.0` plus `feat:` produces `1.3.0-beta` before `fix:` produces `1.3.0-beta.1`. Setting `"prerelease-type": "beta.1"` yields `1.3.0-beta.1` immediately; subsequent increments match `/(?<number>\d+)(?=\D*$)/` and advance cleanly to `1.3.0-beta.2`, `1.3.0-beta.3`, and so on.
3. Escalating from a patch beta to a minor or major beta preserves the numeric suffix. Same-or-lower bumps increment `.N` (`1.2.0` + `feat:` -> `1.3.0-beta.1` -> +`fix:` -> `1.3.0-beta.2` -> +`feat:` -> `1.3.0-beta.3`). Escalating a patch beta with `feat:` when `patch > 0` calls `MinorVersionUpdate.bump(version)` (`src/versioning-strategy.ts`, lines 41 to 70), which retains `version.preRelease` verbatim: `1.2.1-beta.1` + `feat:` produces `1.3.0-beta.1`, while `1.2.1-beta.2` + `feat:` produces `1.3.0-beta.2` (monotonic SemVer, without resetting `.2` to `.1`). Likewise, `1.3.0-beta.3` + `BREAKING CHANGE:` calls `MajorVersionUpdate` and produces `2.0.0-beta.3`.
4. Initial bootstrap requires explicit `"initial-version"`. In `src/strategies/base.ts` (lines 566 to 573 and 756 to 762), `Simple` inherits the default initial version `"1.0.0"`, and `buildNewVersion()` skips `versioningStrategy.bump()` when no prior release exists. New repositories with `{}` manifests must set `"initial-version": "0.1.0-beta.1"` in Track 1 and `"initial-version": "0.1.0"` in Track 2 to avoid jumping directly to `1.0.0`.
5. Pre-1.0 bump rules must match across both tracks. Both configs set `"bump-minor-pre-major": true` and `"bump-patch-for-minor-pre-major": false` so Track 1 and Track 2 compute the same target version from `0.1.0` (`fix:` -> `0.1.1[-beta.1]`, `feat:` or `feat!:` -> `0.2.0[-beta.1]`). Graduate to `1.0.0` explicitly with a `Release-As: 1.0.0` commit footer.
6. `release-type: "simple"` keeps mutated files disjoint. In `src/strategies/simple.ts` (lines 22 to 54) and `src/github.ts` (lines 858 to 861), `Simple` updates `changelogPath` (`createIfMissing: true`) and `versionFile` (default `"version.txt"`, `createIfMissing: false`). When no `version.txt` exists, Track 1 writes only `CHANGELOG-BETA.md` and `.release-please-manifest-beta.json`, while Track 2 writes only `CHANGELOG.md` and `.release-please-manifest.json`. If a repository maintains `version.txt`, configure `"version-file": "version-beta.txt"` in Track 1 to avoid cross-branch conflicts. For language strategies (`node`, `python`, `rust`) or shared `extra-files` (`package.json`, `pyproject.toml`), Track 1 bumps the manifest to `X.Y.Z-beta.N`, merging `devel -> main` carries it forward, Track 2 bumps to `X.Y.Z`, and the post-release back-merge restores `X.Y.Z` to `devel`.
7. Never pass `release-type` as a `release-please-action` input in manifest mode. In `googleapis/release-please-action@v5.0.4/src/index.ts` (lines 92 to 124), passing `release-type` under `with:` switches the action into `Manifest.fromConfig()` and silently ignores `config-file` and `manifest-file`. Pass only `token`, `target-branch`, `config-file`, and `manifest-file` in workflow YAML.
8. `exclude-paths` matches directories only. In `src/util/commit-exclude.ts` (line 61), matching checks `file.indexOf(path + '/') === 0`, so root filenames such as `"CHANGELOG-BETA.md"` are ignored. Use `chore(...)` commit messages (hidden by default `changelog-sections`) for bookkeeping commits so they never trigger release PRs.

## Why Track 1 and Track 2 never collide

Three mechanisms in `release-please` keep `devel` and `main` independent:

* Disjoint state files: Track 1 owns `.release-please-manifest-beta.json` and `CHANGELOG-BETA.md`; Track 2 owns `.release-please-manifest.json` and `CHANGELOG.md`.
* Exact-version release lookup (`src/manifest.ts`, lines 571 to 608): Track 2 reads `.release-please-manifest.json` (for example, `"1.2.0"`) and searches GitHub Releases and tags for that exact version string. Merged `v1.3.0-beta.N` tags are skipped.
* Branch-scoped PR branches and queries (`src/util/branch-name.ts`, lines 69 to 73; `src/manifest.ts`, lines 1001 and 1172): Track 1 uses head branch `release-please--branches--devel` and Track 2 uses `release-please--branches--main`. `pullRequestIterator(targetBranch)` filters strictly on `baseRefName === targetBranch`, so the default `autorelease: pending` and `autorelease: tagged` labels never collide between tracks.

## Why force-rebasing `devel` over tagged beta commits is broken

Rebasing `devel` onto `main` and force-pushing after a production release breaks Git provenance, `release-please` history scanning, and SLSA compliance:

1. Orphaned beta tags: rewriting commits `D1..D4` detaches published tags (`v1.3.0-beta.1`, `v1.3.0-beta.2`) from `devel`'s ancestry, leaving dangling tagged commits with broken branch provenance.
2. Broken `release-please` SHA lookup: `src/manifest.ts` (line 669) walks `mergeCommitIterator("devel")` until it encounters the commit SHA of the last release. If `.release-please-manifest-beta.json` references an orphaned commit SHA, `release-please` misses the stop marker, rescans up to `commit-search-depth` (500 commits), and regenerates duplicate changelog entries.
3. Ruleset and SLSA v1.2 Source Track violation: SLSA v1.2 Source Level 2 and above require immutable history (`non_fast_forward` and `deletion` rules active) on protected branches. Both `main` and `devel` Rulesets therefore enable `non_fast_forward` and `deletion` protection, prohibiting force pushes entirely.

## Conflict-free promotion and mandatory post-release back-merge

Follow this exact Git DAG lifecycle for every release cycle:

1. Feature work: cut `epic/*`, `feat/*`, or `fix/*` branches from freshly synced `devel` using `./scripts/start_epic.sh`. Merge into `devel` via PR (squash or rebase-merge) using Conventional Commits.
2. Beta releases on `devel`: each push to `devel` runs Track 1, which opens or updates `release-please--branches--devel` (`chore(devel): release 1.3.0-beta.1`). Merging that PR creates GitHub Prerelease `v1.3.0-beta.1` on immutable commit `D2`, followed by `v1.3.0-beta.2` on `D4`.
3. Production promotion (`devel -> main`): open a PR from `devel` into `main` and merge using a **merge commit** (`M2` with parents `M1` and `D4`).
   * The `protect-main` Ruleset must include `"merge"` in `allowed_merge_methods` (`["merge", "squash"]`).
   * Do not squash-merge `devel` into `main`. Squashing severs the common ancestor at `D4`, causes repeated merge conflicts on back-merge, and collapses individual Conventional Commits that `release-please` needs for `CHANGELOG.md`.
   * Merging `M2` onto `main` triggers Track 2, which walks `M2 -> D4..D1 -> M1 (v1.2.0)`, ignores `chore(devel): release ...` commits, opens `release-please--branches--main` (`chore(main): release 1.3.0`), and upon merge (`M3`) publishes stable release `v1.3.0` (`make_latest: true`, `prerelease: false`).
4. Mandatory post-production back-merge (`main -> devel`) plus beta manifest sync:
   * Why syncing `.release-please-manifest-beta.json` is mandatory: if `main` (`M3`) is merged back into `devel` while `.release-please-manifest-beta.json` still contains `"1.3.0-beta.2"`, the next `fix:` commit on `devel` runs `PrereleasePatchVersionUpdate.bump(1.3.0-beta.2)` and produces `1.3.0-beta.3`, which sorts lower in SemVer than the already-shipped `1.3.0`.
   * Force-push-free sync procedure (automated by `./scripts/sync_upstream.sh --post-release-sync`): create a short-lived branch (`chore/sync-main-to-devel-1.3.0`) from `devel`, merge `origin/main` with `--no-ff`, update `.release-please-manifest-beta.json` so its version matches `.release-please-manifest.json` (`{".": "1.3.0"}`), commit `chore(devel): sync beta manifest to v1.3.0`, push, and merge into `devel` via PR.
   * Source-verified result (`src/manifest.ts`, lines 571 to 705): because `v1.3.0` is an actual GitHub Release whose commit `M3` is now in `devel`'s ancestry, Track 1 resolves `expectedVersion = "1.3.0"` -> `release.sha = M3`, stops scanning at `M3`, ignores `chore(devel): sync ...`, and bumps the next commit on `devel` to `1.3.1-beta.1` (`fix:`) or `1.4.0-beta.1` (`feat:`).
   * Release-cut timing caveat: keep the window between merging `devel -> main`, merging the `main` release PR, and completing the back-merge short, without landing concurrent PRs on `devel` mid-cut. GitHub's GraphQL `Commit.history` traverses commits in reverse-chronological order by commit timestamp, so a commit landed on `devel` with an earlier timestamp than `M3` can sit behind `M3` during traversal.

### Local `git reflog` behavior during upstream sync

Git's wire protocol does not transfer reflogs. `git reflog` is strictly local to each working copy and is preserved locally across fetches and pulls, while `git fetch --all --prune --tags` retrieves all remote branches, tags, and refs from `origin`. `./scripts/sync_upstream.sh` always requires a clean working tree, runs `git fetch --all --prune --tags`, and fast-forwards local `main` and `devel` with `git pull --ff-only` before inspecting divergence.

## How `enforce-main-source-branch` gates PRs to `main`

The required check `enforce-main-source-branch` (`.github/workflows/enforce-main-source-branch.yml`) enforces that changes reach `main` strictly through `devel` without blocking Track 2's automated release PR:

* Trigger: `pull_request` on `branches: [main]`. Never uses `pull_request_target`.
* Permissions and checkout: declares top-level `permissions: {}` and performs zero `actions/checkout` calls, so untrusted PR code is never fetched or executed.
* Injection-safe input handling: passes `BASE_REF`, `HEAD_REF`, `HEAD_REPO`, `BASE_REPO`, `PR_USER_TYPE`, and `PR_USER_LOGIN` through step-level `env:` variables and validates them under `set -euo pipefail`.
* Fail-closed rule: exits `0` only when `BASE_REF == "main"` AND `HEAD_REPO == BASE_REPO` AND either `HEAD_REF == "devel"` OR (`HEAD_REF == "release-please--branches--main"` AND `PR_USER_TYPE == "Bot"`). All fork PRs and all human-opened feature or hotfix branches targeting `main` fail closed.
* Ruleset binding: `protect-main` registers `enforce-main-source-branch` with `integration_id: 15368` (GitHub Actions) so write-access users cannot spoof a passing status check via the Commit Status API.

## Security-Lab-compliant GitHub App token architecture

### Why `GITHUB_TOKEN` fails or stalls `release-please` PRs

Using `GITHUB_TOKEN` for `release-please` hits two separate GitHub platform restrictions:

* PR creation block (`can_approve_pull_request_reviews: false`): GitHub's single Actions workflow setting `can_approve_pull_request_reviews` ("Allow GitHub Actions to create and approve pull requests") gates both PR creation and PR review approval for `GITHUB_TOKEN`. Under the hardened default (`can_approve_pull_request_reviews: false`), `release-please` fails with HTTP 403 (`GitHub Actions is not permitted to create or approve pull requests`) on `POST /repos/{owner}/{repo}/pulls`, even when the job grants `pull-requests: write`.
* Workflow recursion guard (`actions-do-not-trigger-workflows.md`): events created by `GITHUB_TOKEN` (including `push` events and `pull_request` events such as `opened`, `synchronize`, and `reopened`) do not trigger downstream workflow runs. Even when `can_approve_pull_request_reviews: true` is enabled via `--allow-actions-pr-creation` or organization settings, `GITHUB_TOKEN`-created release PRs will not auto-trigger required checks (`workflow-security-audit` and `enforce-main-source-branch`), leaving them pending until a maintainer manually closes and reopens the PR or pushes a commit.

User personal access tokens (classic or fine-grained PATs) are not a valid substitute on `main`: PAT-authored PRs report `PR_USER_TYPE == "User"`, which `enforce-main-source-branch.yml` rejects on `main` (it permits only `PR_USER_TYPE == "Bot"` for `release-please--branches--main`), and PATs tie automation to an individual account.

Minting a short-lived GitHub App installation token via `actions/create-github-app-token@v3.5.0` opens PRs as a `Bot` account, works while keeping `can_approve_pull_request_reviews: false`, triggers downstream CI checks and tag workflows automatically, and revokes the installation token in the action's `post` step (`skip-token-revoke: false`).

### Context availability rule and the `HAS_RELEASE_PLEASE_APP_KEY` env pattern

Per GitHub documentation (`contexts.md`, lines 97, 100, and 110):

* `jobs.<job_id>.if` permits `github`, `needs`, `vars`, and `inputs`. Both `secrets` and `env` are disallowed.
* `jobs.<job_id>.steps[*].if` permits `github`, `needs`, `strategy`, `matrix`, `job`, `runner`, `env`, `vars`, `steps`, and `inputs`. `secrets` is still disallowed, so referencing `secrets.*` directly in any `if:` fails workflow parsing (`Unrecognized named-value: 'secrets'`).
* `jobs.<job_id>.env` permits `secrets`. Evaluating `${{ secrets.RELEASE_PLEASE_APP_PRIVATE_KEY != '' }}` in `jobs.<job_id>.env` computes the literal string `'true'` or `'false'` server-side. The private key itself never enters job-wide `env`, and `steps[*].if` safely tests `env.HAS_RELEASE_PLEASE_APP_KEY == 'true'`.

### Least-privilege workflow pattern with `github.token` fallback

Configure the GitHub App with repository permissions `Contents: Read and write`, `Issues: Read and write` (required by `release-please` to create and apply `autorelease: pending` and `autorelease: tagged` labels), and `Pull requests: Read and write` only (never `Workflows: write`). In `actions/create-github-app-token@v3.5.0`, `client-id` replaces deprecated `app-id`; passing `vars.RELEASE_PLEASE_APP_CLIENT_ID || vars.RELEASE_PLEASE_APP_ID` accepts either a modern Client ID (`Iv...`) or a legacy numeric App ID, while `permission-contents: write`, `permission-issues: write`, and `permission-pull-requests: write` down-scope the minted token.

Keyless OIDC option: `actions/create-github-app-token@v3.5.0` supports keyless OIDC for private organization-owned GitHub Apps when `id-token: write` is added to the job's `permissions:`, `client-id` is passed, `private-key` is omitted, and the `env.HAS_RELEASE_PLEASE_APP_KEY == 'true'` guard on the `app-token` step is removed or adjusted for OIDC. The default templates shipped by `/github-dot-github` use least-privilege private-key authentication without granting `id-token: write` to the `release-please` job.

```yaml
permissions: {}

jobs:
  release-please:
    runs-on: ubuntu-latest
    permissions:
      contents: write
      issues: write
      pull-requests: write
    env:
      HAS_RELEASE_PLEASE_APP_KEY: ${{ secrets.RELEASE_PLEASE_APP_PRIVATE_KEY != '' }}
    outputs:
      releases_created: ${{ steps.release.outputs.releases_created }}
      release_created: ${{ steps.release.outputs.release_created }}
      tag_name: ${{ steps.release.outputs.tag_name }}
      version: ${{ steps.release.outputs.version }}
      sha: ${{ steps.release.outputs.sha }}
    steps:
      - name: Mint short-lived GitHub App token (optional)
        id: app-token
        if: >-
          (vars.RELEASE_PLEASE_APP_CLIENT_ID != '' || vars.RELEASE_PLEASE_APP_ID != '') &&
          env.HAS_RELEASE_PLEASE_APP_KEY == 'true'
        uses: actions/create-github-app-token@acaece7d8da19e4b5d04e168913c70a76932682e # ratchet:actions/create-github-app-token@v3.5.0
        with:
          client-id: ${{ vars.RELEASE_PLEASE_APP_CLIENT_ID || vars.RELEASE_PLEASE_APP_ID }}
          private-key: ${{ secrets.RELEASE_PLEASE_APP_PRIVATE_KEY }}
          permission-contents: write
          permission-issues: write
          permission-pull-requests: write

      - name: Warn on GITHUB_TOKEN fallback when GitHub App token is unconfigured
        if: steps.app-token.outputs.token == ''
        run: |
          set -euo pipefail
          echo "::warning::No RELEASE_PLEASE_APP_* GitHub App token was minted; falling back to GITHUB_TOKEN. PR creation with GITHUB_TOKEN fails with HTTP 403 unless 'Allow GitHub Actions to create and approve pull requests' (can_approve_pull_request_reviews: true) is enabled in repo/org Actions settings (or provisioned with --allow-actions-pr-creation). Note that GITHUB_TOKEN PRs do not auto-trigger required pull_request checks; configure a scoped GitHub App (Contents, Issues, Pull requests: Read and write) for fully automated hardened releases."

      - name: Run release-please
        id: release
        uses: googleapis/release-please-action@27f1e904f8f8f51ba798e71484ab92895a74d0dc # ratchet:googleapis/release-please-action@v5.0.4
        with:
          token: ${{ steps.app-token.outputs.token || github.token }}
          target-branch: devel
          config-file: release-please-config-beta.json
          manifest-file: .release-please-manifest-beta.json
```

If neither App variable nor secret is configured, the `app-token` step skips, the preflight warning step logs the fallback caveat, and `release-please` falls back to `github.token`. That fallback only opens PRs when `can_approve_pull_request_reviews: true` is enabled in repository or organization Actions settings (for example via `--allow-actions-pr-creation`, unless an org policy locks it to `false`); under the hardened default (`can_approve_pull_request_reviews: false`), `release-please` fails with HTTP 403 on PR creation. Even with `can_approve_pull_request_reviews: true`, `GITHUB_TOKEN`-created PRs do not auto-trigger `pull_request` workflows and require a manual close/reopen or commit push for required checks to run.

### Job isolation across release workflows

Because `release-please-action` uses GitHub's REST and GraphQL APIs exclusively, the `release-please` job performs no `actions/checkout`. Downstream build, attestation, and asset publication run in isolated jobs gated on `release_created == 'true' || releases_created == 'true'`:

* `manual-approval` (when triggered via `workflow_dispatch`): bound to `environment: beta-release` or `environment: production-release` so manual runs require CODEOWNER approval.
* `release-please`: `permissions: { contents: write, issues: write, pull-requests: write }`, zero checkout.
* `build-artifact`: `permissions: { contents: read }`, checks out `${{ needs.release-please.outputs.sha || github.sha }}` with `persist-credentials: false`, produces a deterministic archive and `SHA256SUMS`, and uploads via SHA-pinned `actions/upload-artifact@v7.0.2`.
* `attest-provenance`: bound to `environment: beta-release` or `environment: production-release`, `permissions: { id-token: write, attestations: write, contents: read }` (explicitly no `contents: write`), downloads artifacts to `${{ runner.temp }}/release-artifacts` via SHA-pinned `actions/download-artifact@v8.0.2`, and signs provenance via SHA-pinned `actions/attest-build-provenance@v4.2.2`.
* `attach-release-assets` (`release-production.yml` only): `permissions: { contents: write }`, downloads verified artifacts into `${{ runner.temp }}/release-artifacts`, and uploads assets to the GitHub Release via `gh release upload` using `env:` variables (`GH_TOKEN`, `TAG_NAME`).

## Separating `ratchet` SHA pinning, SLSA Build provenance, and SLSA Source integrity

These three mechanisms protect distinct points in the software supply chain and do not substitute for one another:

| Layer | Mechanism | What it proves or enforces | What it does NOT prove |
| --- | --- | --- | --- |
| CI dependency immutability | `sethvargo/ratchet` + 40-char commit SHA pinning + `sha_pinning_required: true` | Third-party GitHub Actions and container images invoked in `.github/workflows/*.yml` resolve to exact immutable commits rather than mutable tags (`@v4`, `@main`). | Does not prove how an artifact was built or whether source commits were reviewed. |
| SLSA v1.2 Build Track | Isolated `build-artifact` + `attest-provenance` (`actions/attest-build-provenance` or `slsa-framework/actions` watcher) + `gh attestation verify` / `slsa-verifier build` | Cryptographically binds an artifact's SHA-256 digest to a specific repository commit, workflow file, and hosted builder via signed `https://slsa.dev/provenance/v1` attestation. | Does not verify that the source commit itself passed code review, branch protection, or signature rules. |
| SLSA v1.2 Source Track | Branch and tag Rulesets (`deletion`, `non_fast_forward`, `required_signatures`, `CODEOWNERS` review, required CI checks), Safe Expunging Process, and an optional Source VSA issuer (`compute_slsa_source.yml`) | Enforces and (when a Source VSA issuer is active) cryptographically attests VCS history immutability, tag immutability, continuous technical controls, and two-party review. | Does not attest the build environment or artifact binary digest produced from that source revision. |
