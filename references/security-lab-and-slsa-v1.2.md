# GitHub Security Lab compliance, `ratchet` pinning, and SLSA v1.2

This reference documents the four GitHub Security Lab hardening guides, the live-verified 40-character commit SHA catalog, `sethvargo/ratchet` `v0.12.0` usage and checksums, and an honest mapping to SLSA v1.2 Build and Source Tracks.

## December 2026 SLSA and attestation updates

Three upstream changes verified live via `gh api` on 2026-12-18 shape the workflow templates in `/github-dot-github`:

1. `slsa-framework/slsa-github-generator` and `slsa-framework/slsa-verifier` were archived on 2026-12-02. Use GitHub Artifact Attestations (`actions/attest` or `actions/attest-build-provenance`) verified with `gh attestation verify`, or adopt the active SLSA Framework replacements: `slsa-framework/actions` (`v0.2.3`, providing `attest_actions.yml` backed by `slsa-attester` for Build Level 3 provenance and `compute_slsa_source.yml` for the Source Track) and `slsa-framework/verifier` (`v0.1.3`, shipping the `slsa-verifier` binary with new `build`, `source`, and `vsa` subcommands).
2. `actions/attest-build-provenance@v4.2.2` is a thin composite wrapper over `actions/attest@v4.2.2`. Both share the same core inputs; `actions/attest` directly adds `sbom-path` and `$GITHUB_ARTIFACTS_LIST` auto-discovery.
3. GitHub Artifact Attestations plan gate: available on public repositories under all current plans (Free, Pro, Team, Enterprise), and on private or internal repositories under GitHub Enterprise Cloud (not supported on GitHub Enterprise Server).

## Compliance matrix across all four GitHub Security Lab guides

Live sources consulted:

* Part 1 (Preventing pwn requests, revised 2026-06-17): `https://securitylab.github.com/resources/github-actions-preventing-pwn-requests/`
* Part 2 (Untrusted input): `https://securitylab.github.com/resources/github-actions-untrusted-input/`
* Part 3 (Trusting building blocks): `https://securitylab.github.com/resources/github-actions-building-blocks/`
* Part 4 (New patterns and mitigations, 2025-01-16): `https://securitylab.github.com/resources/github-actions-new-patterns-and-mitigations/`

| Guide | Vulnerability or rule | Workflow template requirement | `verify_security.sh` static or live check |
| --- | --- | --- | --- |
| Parts 1 and 4 | `pull_request_target` with untrusted PR checkout or code execution (exposes write tokens and secrets, bypasses fork approval, and poisons the default-branch cache even with `permissions: {}`) | Ban `pull_request_target` in CI and PR workflows. Use `pull_request` for builds, tests, and `enforce-main-source-branch`. Never check out `head.sha` or `head.ref` under `pull_request_target`. | Static: fail if `pull_request_target` appears anywhere in `.github/workflows/*.yml`. |
| Parts 1 and 4 | `workflow_run` privilege escalation and artifact poisoning (an attacker alters a triggering workflow's `on:` clause in a fork PR to fire a privileged `workflow_run`, or injects poisoned artifacts into workspace, outputs, or `GITHUB_ENV`) | Avoid `workflow_run`. If an isolated `pull_request` to privileged-commenter split is ever required: restrict `branches: [main, devel]`, gate jobs with `if: github.event.workflow_run.event != 'pull_request' && github.event.workflow_run.conclusion == 'success'` (or verify `head_repository.full_name == github.repository`, never `github.repository_owner` alone because it always equals the base org), download artifacts only into `${{ runner.temp }}/<subdir>`, keep `digest-mismatch: error` (default in `download-artifact@v8`), and parse downloaded data strictly without executing binaries or writing untrusted values to `GITHUB_ENV`. | Static: flag any `workflow_run` lacking a `branches:` filter or `workflow_run.conclusion` / `event` gate; flag any `actions/download-artifact` inside `workflow_run` missing `path: ${{ runner.temp }}/...` or setting `digest-mismatch: ignore`. |
| Parts 1 and 2 | Git credential persistence on disk (`actions/checkout` defaults `persist-credentials: true`, writing `GITHUB_TOKEN` into `.git/config`) | Set `persist-credentials: false` on every `actions/checkout` step. If an isolated push-only job strictly requires persisted credentials (such as `compute_slsa_source`), isolate it completely from untrusted steps. | Static: inspect every `uses: actions/checkout@*` step and fail if `with.persist-credentials` is not `false` (unless explicitly annotated `# security:persist-credentials-required` on an isolated push job). |
| Parts 1 and 4 | TOCTOU races, non-default branch drift, and IssueOps (`issue_comment`) pitfalls | Ban `issue_comment` workflows that check out or execute PR code (actor checks, forgeable commit timestamps, and repository checks do not prevent TOCTOU). Never hardcode GitHub usernames in `if:` actor allowlists. Always check out immutable `head.sha` rather than mutable `head.ref`. Keep workflow security fixes synchronized across both `main` and `devel`. | Static: fail on `issue_comment` combined with `actions/checkout`, hardcoded `github.actor == '...'` allowlists, or `ref: ${{ github.event.pull_request.head.ref }}` / `${{ github.head_ref }}`. Live API: warn if `.github/workflows/` diverges between `main` and `devel`. |
| Part 2 | Untrusted input script and command injection (`${{ }}` expands before shell parsing; untrusted fields include `issue.title`/`body`, `pull_request.title`/`body`, `comment.body`, `review.body`, `pages.*.page_name`, `commits.*.message`, `head_commit.message`, `*.author.name`/`email`, `pull_request.head.ref`/`label`, `pull_request.head.repo.default_branch`, and `github.head_ref`) | Forbid `${{ github.event.* }}`, `${{ github.head_ref }}`, untrusted `${{ inputs.* }}`, and `${{ secrets.* }}` inside `run:` or `actions/github-script` `script:` blocks. Pass all untrusted inputs and secrets through step-level `env:` and double-quote `"$VAR"` in shell scripts. Avoid actions that double-evaluate templates. | Static: audit every `run:` and `script:` block and fail on `${{` interpolation of `github.event.*`, `github.head_ref`, `inputs.*`, or `secrets.*`. |
| Part 3 | Over-privileged `GITHUB_TOKEN` and third-party action token exposure (every `uses:` step can access `GITHUB_TOKEN` via default inputs and any job-scoped secret) | Set repository default workflow permissions to `read` with `can_approve_pull_request_reviews: false` (hardened default; blocks both `GITHUB_TOKEN` PR creation and approval, requiring a least-privilege GitHub App with `Contents`, `Issues`, and `Pull requests: Read and write` for `release-please`; user PATs are discouraged and rejected on `main` by `enforce-main-source-branch`). An explicit `--allow-actions-pr-creation` opt-in sets `can_approve_pull_request_reviews: true` while keeping `default_workflow_permissions: "read"` and `require_code_owner_review: true` as the approval guard (org policy locks return HTTP 409; `GITHUB_TOKEN`-created PRs do not auto-trigger `pull_request` checks due to GitHub's recursion guard). Declare top-level `permissions: {}` (deny-all) in every workflow file, grant minimal per-job `permissions:` only where needed (including `issues: write` and `permission-issues: write` on `release-please` jobs for `autorelease:*` labels), and never give `contents: write` or `id-token: write` to untrusted build or test jobs. | Static: fail if any workflow omits top-level `permissions: {}` or declares `read-all` / `write-all`, or if `release-beta.yml` / `release-production.yml` omits `issues: write` (or `permission-issues: write` when `create-github-app-token` is present). Live API: query `GET /repos/{owner}/{repo}/actions/permissions/workflow`; always fail Check `7.1` if `default_workflow_permissions != "read"`, pass Check `7.1` when `can_approve_pull_request_reviews == false` (with sub-check `7.1a` emitting an advisory `WARN` if `release-please` workflows exist without a repo-level `RELEASE_PLEASE_APP_CLIENT_ID` / `RELEASE_PLEASE_APP_ID` variable), and fail Check `7.1` on `can_approve_pull_request_reviews == true` unless `--allow-actions-pr-creation` is passed. |
| Part 3 | Mutable action and container references (`@main`, `@v4`, and short SHAs can move or collide) | Pin 100% of third-party `uses:` and `image:` refs to full 40-character commit SHAs (`# ratchet:<owner>/<repo>@vX.Y.Z`) and enforce `ratchet lint` in CI plus `sha_pinning_required: true` in repository Actions settings. Review Dependabot action-bump diffs instead of auto-merging blindly. | Static: run `ratchet lint .github/workflows/*.yml` plus regex defense-in-depth verifying `@[0-9a-f]{40}` on every non-local `uses:` (permitting `# ratchet:exclude` only for SLSA L3 reusable workflows). Live API: verify `sha_pinning_required == true`. |
| Part 4 and SLSA | Cache poisoning and build-versus-attestation isolation (`permissions: {}` does not stop cache writes; steps in the same job share the runner filesystem and OIDC `id-token`) | Never share caches between untrusted PR workflows and release build or attestation jobs. Isolate `build-artifact` (no `id-token: write`, no `attestations: write`) from `attest-provenance` (no arbitrary build scripts, no `contents: write`). | Static: fail if an attestation job combines arbitrary build `run:` steps with `id-token: write` or `contents: write`; warn if release workflows restore PR caches. |

## Verified 40-character commit SHA catalog

All tags, publication timestamps, tag object types, and dereferenced 40-character commit SHAs below were verified live against the GitHub API on 2026-12-18. All major GitHub Actions listed below run on Node 24 except legacy `release-please-action@v4.4.1` (Node 20).

| Repository | Tag | Published (UTC) | Tag type | Exact 40-char commit SHA | Notes |
| --- | --- | --- | --- | --- | --- |
| `googleapis/release-please-action` | `v5.0.4` | `2026-12-18T16:28:53Z` | commit (`v5` annotated `d924ee204dc18e07d755af374de815a1fe5b2c90`) | `27f1e904f8f8f51ba798e71484ab92895a74d0dc` | Node 24; bundles `release-please ^17.13.1`. Recommended default. |
| `googleapis/release-please-action` | `v4.4.1` | `2026-04-13T14:23:28Z` | commit (`v4` annotated `8b8fd2cc23b2e18957157a9d923d75aa0c6f6ad5`) | `5c625bfb5d1ff62eadeeb3772007f7f66fdcf071` | Final legacy Node 20 v4 release (`release-please 17.3.0`). |
| `actions/checkout` | `v7.0.1` | `2026-07-20T15:10:05Z` | commit | `3d3c42e5aac5ba805825da76410c181273ba90b1` | Node 24; adds `allow-unsafe-pr-checkout: false` guard. Always set `persist-credentials: false`. |
| `actions/create-github-app-token` | `v3.5.0` | `2026-12-18T16:07:11Z` | commit | `acaece7d8da19e4b5d04e168913c70a76932682e` | Node 24; adds `permission-*` scoping, deprecates `app-id` in favor of `client-id`, and adds OIDC auth for private org Apps. |
| `actions/attest` | `v4.2.2` | `2026-08-04T20:36:29Z` | lightweight | `1e69f48acb82d1966a394da916b4c1698aa569d6` | GitHub-native attestation action (Build L2 in-job; Build L3 inside a reusable workflow). Adds `sbom-path` and `$GITHUB_ARTIFACTS_LIST`. |
| `actions/attest-build-provenance` | `v4.2.2` | `2026-08-06T19:59:04Z` | lightweight (`v4` annotated `8beda2b7...`) | `4d101475d8b20a2381f78447822ac1eab6504dd8` | Composite wrapper over `actions/attest@1e69f48...`. Requires `id-token: write`, `attestations: write`, `contents: read`. |
| `actions/upload-artifact` | `v7.0.2` | `2026-10-07T10:08:14Z` | lightweight | `cf430e030ddbb5b0abf93d22962f4752f3646cd9` | Node 24; outputs `artifact-id`, `artifact-url`, and SHA-256 `artifact-digest`. |
| `actions/download-artifact` | `v8.0.2` | `2026-10-07T10:09:51Z` | lightweight | `9000827ccba6bdab643e8b6fd33ac0654aef8333` | Node 24; defaults to `digest-mismatch: error`. Download into `${{ runner.temp }}/...`. |
| `sethvargo/ratchet` | `v0.12.0` | `2026-07-18T00:47:15Z` | annotated (`9e9708598dff2e728f171f0c4e91bf943bbda78b`) | `9ca118155b0f79464185703a50da367e111107cd` | Always pass `with.version: 'v0.12.0'` alongside the pinned SHA. |
| `slsa-framework/actions` | `v0.2.3` | `2026-11-25T13:50:34Z` | annotated (`52bedcde...`) | `319b4deaa17afa912337a6f797b78fbe611eaf0a` | Active replacement for archived `slsa-github-generator`. Provides `attest_actions.yml` and `compute_slsa_source.yml`. |
| `slsa-framework/verifier` | `v0.1.3` | `2026-12-16T00:07:46Z` | annotated (`55c2686e...`) | `0b91f72dbec0db17175611b52835177be1f156bb` | Active replacement for archived `slsa-verifier`. Binary `slsa-verifier` with `build`, `source`, and `vsa` subcommands. |
| `slsa-framework/slsa-github-generator` | `v2.1.0` | `2025-02-24T19:32:29Z` | lightweight | `f7dd8c54c2067bafc12ca7a55595d5ee9b75204a` | ARCHIVED 2026-12-02. Listed for historical verification only. |
| `slsa-framework/slsa-verifier` | `v2.7.1` | `2025-06-27T15:41:51Z` | lightweight | `ea584f4502babc6f60d9bc799dbbb13c1caa9ee6` | ARCHIVED 2026-12-02. Listed for verifying legacy v2.1.0 attestations only. |

## `sethvargo/ratchet` `v0.12.0` reference

Release URL: `https://github.com/sethvargo/ratchet/releases/tag/v0.12.0` (published `2026-07-18T00:47:15Z`, annotated tag `9e9708598dff2e728f171f0c4e91bf943bbda78b`, commit `9ca118155b0f79464185703a50da367e111107cd`).

### Deterministic installation and verified SHA-512 checksums

Prefer installing the checksum-verified static binary (`./scripts/pin_actions.sh --install` automates this):

```bash
VERSION="0.12.0"
OS="linux"    # linux or darwin
ARCH="amd64"  # amd64 or arm64

curl -sSfLO "https://github.com/sethvargo/ratchet/releases/download/v${VERSION}/ratchet_${VERSION}_${OS}_${ARCH}.tar.gz"
curl -sSfLO "https://github.com/sethvargo/ratchet/releases/download/v${VERSION}/ratchet_${VERSION}_SHA512SUMS"
sha512sum -c --ignore-missing "ratchet_${VERSION}_SHA512SUMS"
tar -xzf "ratchet_${VERSION}_${OS}_${ARCH}.tar.gz" ratchet
```

Verified `ratchet_0.12.0_SHA512SUMS`:

* `ratchet_0.12.0_linux_amd64.tar.gz`: `0d14cb829d3f5068454402f8198b0d9a29b776c8a070ef3f7e7bbb4f53d16aa15309f8e5042cbb3330b2d415b3c058ef269be946cc267098e2e4ad8a75fa1b5c`
* `ratchet_0.12.0_linux_arm64.tar.gz`: `ce5e53eedc7b6f4767a014ec8d4533833c0316cfe09861ca222c38f2bb6a01abee02be027f3c19dc92955908a864851f920b8e59026ebc8fb090bec460ed418f`
* `ratchet_0.12.0_darwin_amd64.tar.gz`: `eafc61c49abb0a8599eb56f04b4ca5e9356ffaec18b9d4dfe6dc46190325d40eead50f8cb323f8f15b8e97736aa9e97a0d95085c83b4a1ab1205112afec5666d`
* `ratchet_0.12.0_darwin_arm64.tar.gz`: `6088443f3fc09ff86de8fd22c39808dca9379d10c3fb6e16a7a1621aaee3fa5e059b251273fd48b4f977aa470631e8d9df93a4e3a1274347825126374a265660`

Go fallback install:

```bash
go install github.com/sethvargo/ratchet@v0.12.0
```

### GitHub Action caveat

`sethvargo/ratchet`'s `action.yml` downloads `inputs.version` (default `'latest'`) via `gh release download` without verifying `SHA512SUMS`. Always pin both the action commit SHA and `with.version`:

```yaml
- uses: sethvargo/ratchet@9ca118155b0f79464185703a50da367e111107cd # ratchet:sethvargo/ratchet@v0.12.0
  with:
    files: '.github/workflows/*.yml'
    version: 'v0.12.0'
```

### Verified CLI subcommands and operational caveats

* `ratchet lint [FLAGS] [FILE...]`: offline CI and local audit command (zero network calls; exits non-zero if any ref is unpinned). Flags: `-parser` (default `actions`), `-format` (`actions`, `human`, `json`, `lsp`, `null`; auto-selects `actions` when `GITHUB_ACTIONS` is set).
* `ratchet check`: hidden and deprecated in `v0.12.0`. Always use `ratchet lint`.
* `ratchet pin [FLAGS] [FILE...]`: resolves unpinned refs and appends `# ratchet:<original>`. Flags: `-parser` (`actions`, `circleci`, `cloudbuild`, `drone`, `gitlabci`, `tekton`), `-out`, `-concurrency`, `-bake-delay <duration>` (also `RATCHET_BAKE_DELAY`, rejecting tags or commits newer than the delay). Uses `GITHUB_TOKEN` for API rate limits.
* `ratchet update [FLAGS] [FILE...]`: unpins via `# ratchet:` comments, re-resolves within original constraints, and re-pins.
* `ratchet upgrade [FLAGS] [FILE...]`: upgrades GitHub Actions across major constraints (such as `v4` -> `v5`), updates `# ratchet:` comments, and re-pins (`-pin=true` default). Applies to Actions only, not container images.
* `ratchet unpin [-out PATH] [FILE...]`: offline revert back to `# ratchet:` comments.
* Inline exclusion: `# ratchet:exclude` (exact substring, no interior spaces, applies to that single line).
* Formatting and container-wrapper caveats: `ratchet` always rewrites files with 2-space YAML indentation and ignores YAML anchors/aliases and `${{ }}` interpolated refs. If a local `ratchet` executable is a container wrapper mounting `${PWD}:${PWD}`, invoking it from the target repository root with relative workflow paths (`.github/workflows/*.yml`) avoids mount failures.

## SLSA v1.2 Build Track mapping

Specification reference: `https://slsa.dev/spec/v1.2/`. Provenance uses `in-toto Statement/v1` with `predicateType: "https://slsa.dev/provenance/v1"`. Required predicate fields at Build Level 1 and above are `predicate.buildDefinition.buildType`, `predicate.buildDefinition.externalParameters`, and `predicate.runDetails.builder.id`.

| Build level | SLSA v1.2 requirement | Exact GitHub Actions mapping |
| --- | --- | --- |
| Build L1 | Consistent build process generates and distributes provenance (unsigned; catches mistakes only). | Unsigned metadata emitted during CI. |
| Build L2 | Hosted build platform plus authentic signed provenance issued by the platform control plane (`subject` digest may be tenant-provided). | Calling `actions/attest-build-provenance@v4.2.2` or `actions/attest@v4.2.2` in a repository workflow achieves **SLSA v1.2 Build L2**. Even in a separate job, tenant-authored workflow code controls the runner and can modify what gets passed to the attest step, so GitHub Docs and `gh attestation verify` classify standard in-repo attestation as Build L2, not L3. |
| Build L3 | Build L2 plus unforgeable provenance (signing identity inaccessible to user-defined build steps; `externalParameters` fully enumerated) and an isolated ephemeral build environment where cache poisoning cannot alter build output. | Two active paths exist in December 2026: (1) invoke `slsa-framework/actions/.github/workflows/attest_actions.yml@v0.2.3` as a dedicated reusable workflow job (`id-token: write`, `actions: read`, `contents: read`; pass `build-from-source: false`, `version: v0.1.1`, `verify: true` because `build-from-source` defaults to `true` in `v0.2.3`), which observes sibling build jobs via GitHub API and signs `https://slsa.dev/buildtypes/watcher/v1` provenance under `slsa-framework/actions`'s OIDC identity; or (2) place both the build and `actions/attest` inside a vetted reusable workflow that callers cannot inject arbitrary build commands into, verified with `gh attestation verify --signer-workflow ... --deny-self-hosted-runners`. |

### Why SLSA L3 reusable workflows use `@vX.Y.Z` tag refs with `# ratchet:exclude`

GitHub Actions embeds the exact `uses:` ref into the OIDC signing certificate's `job_workflow_ref` Subject Alternative Name (`...@refs/tags/v0.2.3` versus `...@<40-char-sha>`). Legacy `slsa-github-generator` + `slsa-verifier` matched that SAN strictly against an allowlist of full semver tags (`@refs/tags/vX.Y.Z`) and rejected raw commit SHAs or short tags (`@v2`). In the active `slsa-framework/actions@v0.2.3` and `slsa-framework/verifier@v0.1.3` pair, pinning a full release tag (`@v0.2.3 # ratchet:exclude`, never a mutable branch) remains recommended so consumers can pin the human-auditable `attest_actions.yml@refs/tags/v0.2.3` SAN directly, although pinning by commit SHA (`@319b4deaa17afa912337a6f797b78fbe611eaf0a`) also works when consumers pin `@<sha>` or rely on the verifier's builder registry.

## SLSA v1.2 Source Track mapping (honest, non-overclaiming)

Specification references: `https://slsa.dev/spec/v1.2/source-requirements` and `https://slsa.dev/spec/v1.2/source-example-controls`.

Hard specification rule: *"If the SCS DOES NOT generate a VSA for a revision, the revision has Source Level 0."* Even with hardened Rulesets, signed commits, and required code reviews, a repository remains formally at **SLSA v1.2 Source Level 0** until a Source Control System or workflow emits contemporaneous Source Provenance and a Source Verification Summary Attestation (`https://slsa.dev/verification_summary/v1`, such as via `slsa-framework/actions/.github/workflows/compute_slsa_source.yml@v0.2.3` and `slsa-framework/source-tool` stored in git notes).

All generated `SECURITY.md` files therefore state accurately:

> Implements SLSA v1.2 Source L2-L4 technical controls (History, Protected Refs, Signed Commits, Continuous CI Controls, Code Owner Review); formal Source VSA attestation requires enabling a Source Track VSA issuer.

| Source track level | SLSA v1.2 technical requirements | `/github-dot-github` controls and honest caveats |
| --- | --- | --- |
| Source L1 | Version control with unique repository URI, immutable revision IDs (Git SHA), human-readable diffs, and an issued Source VSA (`SLSA_SOURCE_LEVEL_1`). | Git on GitHub satisfies the VCS controls. Requires a Source VSA issuer for formal L1 attestation. |
| Source L2 | L1 plus access controls, immutable branch history (no force pushes), immutable release tags (no moving or deleting tags), a documented Safe Expunging Process, Control Continuity tracking, and contemporaneous Source Provenance. | Satisfied technically by `protect-main` and `protect-devel` Rulesets (`deletion` + `non_fast_forward`), `protect-release-tags` (`refs/tags/v*` `deletion` + `update`), `required_signatures` for cryptographic identity attribution, and the Safe Expunging Process documented in `.github/SECURITY.md`. Caveat: using an admin `bypass_actors` entry breaks Control Continuity. |
| Source L3 | L2 plus enforced organization technical controls on Protected Named References, recorded as `ORG_SOURCE_*` properties in Source Provenance and VSA, with documented meaning for each control. | Satisfied technically by `required_status_checks` (`strict_required_status_checks_policy: true`) binding `enforce-main-source-branch` and `workflow-security-audit` (`ratchet lint` plus Security Lab static checks) with `integration_id: 15368`, documented in `.github/SECURITY.md`. |
| Source L4 | L3 plus two-party review on protected branches (uploader plus a distinct trusted reviewer, or two distinct trusted reviewers; final revision approved via stale-review dismissal; informed diffs; optional documented Trusted Robot exceptions such as Dependabot or a `release-please` App). | Satisfied technically by `.github/CODEOWNERS`, `require_code_owner_review: true`, `dismiss_stale_reviews_on_push: true`, and `required_approving_review_count >= 1` ONLY when a distinct second trusted human approves the final commit. Solo-maintainer admin bypass does not satisfy Source L4. Squash-merging feature PRs into `devel` additionally satisfies the example control that every revision reachable from a branch was approved. |

## Consumer verification commands

Parameterized commands ready to include in `.github/SECURITY.md` (replace `<OWNER>`, `<REPO>`, `<RELEASE_WORKFLOW>`, `<TAG>`, `<ARTIFACT_FILE>`, and `<BUNDLE_FILE>`):

### GitHub Artifact Attestations (`gh attestation verify`)

Requires `gh` CLI with native attestation support (verified with `gh version 2.99.0`). Default `--predicate-type` is `https://slsa.dev/provenance/v1`.

Because `release-production.yml` triggers on `push` to `main` (and `release-beta.yml` triggers on `push` to `devel`), the GitHub Actions OIDC certificate records `SourceRepositoryRef` as `refs/heads/main` (or `refs/heads/devel`), not `refs/tags/<TAG>`. Pass `--source-ref refs/heads/main` (or `refs/heads/devel` for beta releases), optionally paired with `--source-digest "$(git rev-parse <TAG>^{commit})"` to pin the exact release commit. Use `--source-ref refs/tags/<TAG>` only for tag-triggered workflows such as `slsa-l3-watcher.yml`.

```bash
# Online verification for production releases (branch-triggered release-production.yml on main)
RELEASE_COMMIT_SHA="$(git rev-parse <TAG>^{commit})"
gh attestation verify <ARTIFACT_FILE> \
  --repo <OWNER>/<REPO> \
  --signer-workflow <OWNER>/<REPO>/.github/workflows/release-production.yml \
  --source-ref refs/heads/main \
  --source-digest "${RELEASE_COMMIT_SHA}" \
  --deny-self-hosted-runners

# Online verification for beta prereleases (branch-triggered release-beta.yml on devel)
gh attestation verify <ARTIFACT_FILE> \
  --repo <OWNER>/<REPO> \
  --signer-workflow <OWNER>/<REPO>/.github/workflows/release-beta.yml \
  --source-ref refs/heads/devel \
  --source-digest "${RELEASE_COMMIT_SHA}" \
  --deny-self-hosted-runners

# Offline verification using a downloaded Sigstore bundle
gh attestation verify <ARTIFACT_FILE> \
  --repo <OWNER>/<REPO> \
  --bundle <BUNDLE_FILE>.jsonl \
  --deny-self-hosted-runners
```

### SLSA Build L3 watcher and Source Track (`slsa-framework/verifier` `v0.1.3+`)

```bash
# Verify Build L3 provenance signed by slsa-framework/actions@v0.2.3
slsa-verifier build attestations.intoto.jsonl <ARTIFACT_FILE> \
  --param expected_source:github.com/<OWNER>/<REPO> \
  --param expected_tag:<TAG> \
  --param 'trusted_builders:[https://github.com/<OWNER>/<REPO>/.github/workflows/<RELEASE_WORKFLOW>.yml@refs/tags/<TAG>]' \
  --signer 'sigstore::https://token.actions.githubusercontent.com::https://github.com/slsa-framework/actions/.github/workflows/attest_actions.yml@refs/tags/v0.2.3' \
  --require-signatures \
  --level 3

# Verify Source Track provenance when compute_slsa_source.yml is enabled
slsa-verifier source --official --level 3 --expected-branch refs/heads/main source-provenance.sigstore.json
```

### Legacy archived `slsa-github-generator` provenance (`slsa-verifier` `v2.7.1`)

Use only when verifying historical artifacts built with archived `slsa-github-generator@v2.1.0`:

```bash
slsa-verifier verify-artifact <ARTIFACT_FILE> \
  --provenance-path <ARTIFACT_FILE>.intoto.jsonl \
  --source-uri github.com/<OWNER>/<REPO> \
  --source-tag <TAG>
```
