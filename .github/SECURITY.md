# Security Policy — stormvault/github-dot-github

## Supported Versions

Only the latest stable release on `main` (and active prerelease builds on `devel`) receive security fixes.

| Track / Branch | Version Line | Supported |
|---|---|---|
| Production (`main`) | Latest stable (`vX.Y.Z`) | Yes |
| Beta (`devel`) | Latest prerelease (`vX.Y.Z-beta.N`) | Best-effort (pre-release) |
| Older tags | `< latest` | No — please upgrade |

## Reporting a Vulnerability

**Do NOT open a public GitHub Issue or Pull Request for suspected security vulnerabilities.**

Report vulnerabilities privately through GitHub Private Vulnerability Reporting:

- **Preferred:** Open a [Private Security Advisory](https://github.com/stormvault/github-dot-github/security/advisories/new) on GitHub.
- **Maintainer Contact:** `@ncouture`

### What to Expect

- **Initial acknowledgment:** within 3 business days.
- **Triage & severity assessment:** within 7 business days.
- **Coordinated disclosure:** we will work with you to validate the issue, develop a fix on a private advisory branch, prepare a release, and credit you (if desired) upon publication.

## Verifying Release Provenance & Artifact Integrity

Every release artifact produced by `stormvault/github-dot-github` is accompanied by cryptographically signed SLSA v1.2 provenance attestations (`predicateType: https://slsa.dev/provenance/v1`) generated in an isolated GitHub Actions attestation job.

### 1. GitHub Artifact Attestations (`gh attestation verify` — Primary)

Requires GitHub CLI (`gh`) v2.49.0+ (verified against `gh` v2.99.0).

```bash
# Online verification for production releases (release-production.yml runs on push to main)
# Optionally pass --source-digest "$(git rev-parse <TAG>^{commit})" to pin the exact release commit
gh attestation verify <ARTIFACT_FILE> \
  --repo stormvault/github-dot-github \
  --signer-workflow stormvault/github-dot-github/.github/workflows/release-production.yml \
  --source-ref refs/heads/main \
  --source-digest <RELEASE_COMMIT_SHA> \
  --deny-self-hosted-runners

# Offline verification using a downloaded Sigstore bundle (.jsonl)
gh attestation verify <ARTIFACT_FILE> \
  --repo stormvault/github-dot-github \
  --bundle <BUNDLE_FILE>.jsonl \
  --deny-self-hosted-runners
```

To verify a beta prerelease artifact from `devel`, pass `--signer-workflow stormvault/github-dot-github/.github/workflows/release-beta.yml`, `--source-ref refs/heads/devel`, and `--source-digest <RELEASE_COMMIT_SHA>` (from `git rev-parse <BETA_TAG>^{commit}`). Note that `--source-ref refs/tags/<TAG>` applies only to tag-triggered workflows such as `.github/workflows/slsa-l3-watcher.yml`.

### 2. Optional SLSA Build L3 Watcher Provenance (`slsa-framework/verifier` v0.1.3+)

If the optional SLSA Build L3 watcher workflow (`.github/workflows/slsa-l3-watcher.yml`) is enabled in this repository, verify the watcher-signed bundle using the active `slsa-framework/verifier` CLI (`slsa-verifier` v0.1.3+):

```bash
slsa-verifier build attestations.intoto.jsonl <ARTIFACT_FILE> \
  --param expected_source:github.com/stormvault/github-dot-github \
  --param expected_tag:<TAG> \
  --param 'trusted_builders:[https://github.com/stormvault/github-dot-github/.github/workflows/slsa-l3-watcher.yml@refs/tags/<TAG>]' \
  --signer 'sigstore::https://token.actions.githubusercontent.com::https://github.com/slsa-framework/actions/.github/workflows/attest_actions.yml@refs/tags/v0.2.3' \
  --require-signatures \
  --level 3
```

If Source Track provenance/VSA generation (`compute_slsa_source.yml`) is also enabled:

```bash
slsa-verifier source --official --level 3 --expected-branch refs/heads/main source-provenance.sigstore.json
```

> **Ecosystem Note:** `slsa-framework/slsa-github-generator` and `slsa-framework/slsa-verifier` were archived on 2026-12-02. Use GitHub Artifact Attestations (`gh attestation verify`) or the active replacements `slsa-framework/actions` (`v0.2.3+`) and `slsa-framework/verifier` (`v0.1.3+`).

## SLSA v1.2 Compliance Posture

### Build Track
- **Default (`release-beta.yml` & `release-production.yml`):** Separate `build-artifact` and `attest-provenance` jobs using `actions/attest-build-provenance` (pinned by 40-char commit SHA) on GitHub-hosted ephemeral runners produce signed **SLSA v1.2 Build Level 2** provenance (`https://slsa.dev/provenance/v1`) without sharing PR caches or granting `contents: write` to the attestation job.
- **Hardened Build L3 (Optional):** Enabling `.github/workflows/slsa-l3-watcher.yml` (backed by `slsa-framework/actions/.github/workflows/attest_actions.yml@v0.2.3`) or delegating build + attestation to a vetted reusable workflow upgrades build provenance to **SLSA v1.2 Build Level 3**.

### Source Track
`stormvault/github-dot-github` implements **SLSA v1.2 Source L2–L4 technical controls**:
- **History & Tag Immutability (Source L2 controls):** Protected `main` and `devel` branch rulesets block force pushes (`non_fast_forward`) and branch deletion (`deletion`); release tags (`refs/tags/v*`) are protected against deletion and mutation.
- **Identity & Attribution (Source L2 controls):** GitHub identity access controls with optional cryptographic commit signing (`required_signatures`).
- **Continuous Technical Controls (Source L3 controls):** Required status checks pinned to GitHub Actions (`integration_id: 15368`):
  - `enforce-main-source-branch`: guarantees pull requests targeting `main` originate solely from same-repo `devel` (or bot-authored `release-please--branches--main`).
  - `workflow-security-audit`: runs `ratchet lint` (100% 40-char SHA pinning) and GitHub Security Lab static checks on all workflow files.
- **Code Owner Review (Source L4 controls):** `.github/CODEOWNERS` (`@ncouture`), `require_code_owner_review: true`, and `dismiss_stale_reviews_on_push: true`. True SLSA Source L4 two-party review is achieved when a distinct second trusted human reviewer approves the final commit without admin bypass.

> **Honest SLSA v1.2 Specification Disclosure:** Per the SLSA v1.2 Source Track specification, a revision without a contemporaneous Source Verification Summary Attestation (VSA) is formally **SLSA Source Level 0** regardless of underlying branch controls. Formal Source Level 1+ claims require enabling a Source Track VSA issuer (such as `slsa-framework/actions/.github/workflows/compute_slsa_source.yml@v0.2.3`).

## Safe Expunging Process (SLSA v1.2 Source L2)

Under normal operation, force pushes and history rewrites on `main`, `devel`, and `v*` release tags are strictly prohibited. History expungement is permitted **only** for critical security leaks (e.g., live credentials committed to history) or binding legal/compliance mandates (e.g., DMCA / PII removal), following this audited procedure:

1. **Contain & Revoke First:** Immediately revoke and rotate any leaked secret, token, or private key *before* touching Git history. Treat any secret pushed to a public or shared remote as permanently compromised.
2. **Incident Record & Authorization:** Open a private security incident record documenting the exact commit SHAs, affected refs, rationale, and approval from `@ncouture` (plus repository administrator sign-off).
3. **Preserve Audit Trail:** Record pre-rewrite branch tips and tag SHAs in the incident record. Note that any history rewrite resets SLSA Source Control Continuity from the expungement date forward.
4. **Scoped Ruleset Exception:** Temporarily enable the minimal scoped bypass or pause `non_fast_forward` only for the affected ref, capturing the GitHub audit log event.
5. **Deterministic Rewrite:** Rewrite history locally in a fresh mirror clone using `git-filter-repo` (never ad-hoc interactive rebases across release tags), verify the leaked object is absent, and push the cleaned refs.
6. **Re-Lock Immediately:** Immediately re-enable `non_fast_forward` and `deletion` rulesets, verify with `scripts/verify_security.sh`, and request GitHub Support garbage collection of cached views/PR refs if sensitive data was exposed.
7. **Publish Transparency Notice:** Document the expungement date, reason category, and new Control Continuity baseline in the repository security advisories or changelog without re-exposing sensitive content.
