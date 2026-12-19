## Summary

<!-- Describe what this PR changes and why. -->

## Target Branch & Release Track

- [ ] Targets **`devel`** (standard feature, bugfix, or chore PR)
- [ ] Targets **`main`** (ONLY permitted for promotion PRs from `devel` using a **Merge Commit**, or bot-authored `release-please--branches--main` PRs)

## Conventional Commit & Versioning Impact

- [ ] Commit messages / PR title follow [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `chore:`, `docs:`, `ci:`, `refactor:`, `test:`)
- [ ] Breaking changes (if any) are explicitly marked with `!` and a `BREAKING CHANGE:` footer

## Security & Quality Checklist

- [ ] No secrets, tokens, credentials, or hardcoded usernames/organization names added
- [ ] Commits are cryptographically signed (if required by repository ruleset)
- [ ] Any `.github/workflows/*.yml` changes include top-level `permissions: {}`, `persist-credentials: false` on every checkout, 100% 40-char SHA-pinned actions (`# ratchet:...`), and zero untrusted expressions in `run:` blocks
- [ ] Tests and security checks pass locally

## Reviewer

Requesting review from `@ncouture`.
