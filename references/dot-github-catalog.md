# GitHub `.github` directory and special repository catalog

This reference documents every supported file and directory inside repository `.github/` folders and account-level `.github` / `.github-private` repositories, verified against GitHub's official documentation (strict Link 0 to Depth 2 crawl).

Root documentation source (Link 0):
`https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-dot-github-directories-and-repositories#files-and-directories-in-github`

## Account-level `.github` and `.github-private` repositories

GitHub treats two special repository names at the organization or personal-account level as shared configuration containers.

### Public `.github` repository (default community health and shared templates)

A repository named `.github` owned by an organization or personal account supplies default community health files and organization-wide resources.

* Visibility requirement: the `.github` repository must be `public` for default community health files and the public organization profile (`profile/README.md`) to take effect.
* Inheritance behavior: once published in `<OWNER>/.github`, default community health files apply automatically to all public and private repositories owned by `<OWNER>` that do not define their own file of that type. GitHub resolves defaults in its web UI without copying files into target repositories or Git clones.
* Search order inside both individual repositories and the account `.github` repository: `.github/` takes precedence first, followed by the repository root, followed by `docs/` (except for files restricted strictly to `.github/`).
* All-or-nothing directory override: if an individual repository defines valid issue templates or `config.yml` inside its own `.github/ISSUE_TEMPLATE/`, GitHub ignores the entire `.github/ISSUE_TEMPLATE/` directory from the account `.github` repository.
* Non-inheriting files: `LICENSE` (must exist per repository so clones and packages carry licensing terms), `CODEOWNERS`, `dependabot.yml`, `workflows/`, `release.yml`, `secret_scanning.yml`, `README.md`, and `GOVERNANCE.md` never inherit from an account `.github` repository.

Shared organization resources stored at the root of a public `<ORG>/.github` repository:

* `profile/README.md`: renders on the public Organization Overview page (requires `public` visibility; unavailable on Enterprise Managed Users).
* `workflow-templates/<name>.yml` and `workflow-templates/<name>.properties.json` (plus an optional `<name>.svg` icon): exposes organization starter workflows under the Actions tab. The `$default-branch` placeholder is automatically replaced with each target repository's default branch. Metadata JSON requires `name` and `description`, with optional `iconName`, `categories`, and `filePatterns`.
* `agents/<AGENT-NAME>.md`: defines organization-level Copilot custom agents usable by organization members even when those members lack direct access to the `.github` repository (supported in both `.github` and `.github-private`).

### Private `.github-private` repository (member-only profile and internal governance)

Organizations can create a companion `<ORG>/.github-private` repository for member-only profiles and internal configuration.

* Visibility requirement: the repository name `.github-private` does not enforce visibility by itself. To render a member-only organization profile README (`profile/README.md`), the repository visibility must be strictly `private` (`internal` visibility does not render a member-only profile README).
* `profile/README.md`: renders on the Organization Overview page for authenticated organization members only.
* `agents/<AGENT-NAME>.md`: hosts internal organization or enterprise Copilot custom agents.
* `copilot/managed-settings.json`: configures enterprise-designated Copilot governance settings (supports `private` or `internal` visibility, though `private` is required if the same repository also hosts a member-only `profile/README.md`).

## Complete `.github/` file and directory reference

| Path (Link 0) | Scope and inheritance | Allowed locations and override order | Key schema and rules (Depth 1 to Depth 2) |
| --- | --- | --- | --- |
| `.github/README.md` | Repository only | `.github/` > root > `docs/` | Truncated above 500 KiB. Personal profile READMEs live at `<USER>/<USER>` root `README.md`. |
| `.github/CODEOWNERS` | Repository only (evaluated per base branch) | `.github/` > root > `docs/` | Evaluated from the PR base branch, not the PR head. Max size 3 MB. Case-sensitive; last matching line wins. Owners (`@<USER>`, `@<ORG>/<TEAM>`, or email) must have explicit `write` access (teams must be visible). No `!` negation, no `[ ]` character ranges, and no `\#` escaping. Protect the file itself with `/.github/CODEOWNERS @<CODEOWNER>` or `* @<CODEOWNER>`. |
| `.github/CODE_OF_CONDUCT.md` | Repository or account default | `.github/` > root > `docs/` | Any non-empty file satisfies the public Community Profile check. |
| `.github/CONTRIBUTING.md` | Repository or account default | `.github/` > root > `docs/` | Linked in the new issue and PR banner, `/contribute`, and repository tabs. |
| `.github/SUPPORT.md` | Repository or account default | `.github/` > root > `docs/` | Linked in the "Helpful resources" sidebar on new issue pages. |
| `.github/SECURITY.md` | Repository or account default | `.github/` > root > `docs/` | Shown under Security -> Security policy. Separate from `VULNERABILITY_REPORT.yml`. |
| `.github/ACCESSIBILITY.md` | Repository or account default | `.github/` > root > `docs/` | Displays an Accessibility tab and link in the repository About panel. |
| `.github/ISSUE_TEMPLATE/` | Repository or account default (directory-level override) | `.github/ISSUE_TEMPLATE/` only (default branch) | Accepts Markdown `.md` (frontmatter `name`, `about`) and YAML Issue Forms `.yml` (required: `name`, `description`, `body`; optional: `title`, `labels`, `projects`, `assignees`, `type`; element types: `markdown`, `input`, `textarea`, `dropdown`, `checkboxes`, `upload`). Labels referenced in templates must exist in the `.github` repository and target repositories. `config.yml` supports `blank_issues_enabled: false` (Write/Maintain/Admin users still see a "Maintainers only" blank issue option) and `contact_links: [{name, url, about}]`. Ordered alphanumerically, YAML forms before Markdown templates. |
| `.github/PULL_REQUEST_TEMPLATE.md` or `PULL_REQUEST_TEMPLATE/` | Repository or account default | `.github/` > root > `docs/` (default branch) | Case-insensitive `.md` or `.txt`. Using a directory enables multiple templates selected via the `?template=<file>` query parameter. YAML form syntax is not supported for PR templates. |
| `.github/DISCUSSION_TEMPLATE/` | Repository or account default | `.github/DISCUSSION_TEMPLATE/` only | Named `<category-slug>.yml`. Requires `body` with at least one non-markdown field; optional `title` and `labels`. Not supported for poll categories. |
| `.github/FUNDING.yml` | Repository or account default | `.github/` only (default branch) | Keys: `github` (1 organization plus up to 4 users), `community_bridge`, `issuehunt`, `ko_fi`, `liberapay`, `open_collective`, `patreon`, `tidelift` (`<npm\|pypi\|rubygems\|maven\|packagist\|nuget>/<pkg>`), `polar`, `buy_me_a_coffee`, `thanks_dev` (`u/gh/<USER>`), `custom` (up to 4 quoted `http(s)://` URLs). Requires the Sponsorships repository feature to be enabled. |
| `.github/VULNERABILITY_REPORT.yml` or `.yaml` | Repository or account default | `.github/` only | Customizes the Private Vulnerability Reporting form on public repositories using GitHub form schema (`checkboxes`, `dropdown`, `input`, `markdown`, `textarea`; supports `min_length`). Enforced on REST API submissions as well; invalid YAML falls back silently to the default form. |
| `.github/dependabot.yml` or `.yaml` | Repository only | `.github/` only (default branch) | Required keys: `version: 2` and `updates: [{package-ecosystem, directory\|directories, schedule: {interval: daily\|weekly\|monthly}}]`. Does not auto-enable on forks. Security alerts are repository settings rather than `dependabot.yml` keys. |
| `.github/workflows/` | Repository only (workflows can be called across repositories as reusable workflows) | `.github/workflows/*.yml` | Disabled by default in forks until explicitly enabled by the fork owner. |
| `.github/release.yml` | Repository only | `.github/release.yml` | Keys: `changelog.exclude.{labels,authors}` and `changelog.categories[*].{title,labels,exclude.{labels,authors}}` (`labels: ["*"]` acts as a catch-all category). |
| `.github/secret_scanning.yml` | Repository only | `.github/secret_scanning.yml` | Uses `paths-ignore: [...]` glob syntax. Automatically closes matching alerts as "ignored by configuration" and excludes those paths from push protection. Max 1,000 entries; ignored entirely if the file exceeds 1 MB. |
| `.github/copilot-instructions.md`, `instructions/`, `agents/`, `skills/`, `prompts/`, `hooks/` | Repository (org or enterprise for `agents/`) | `.github/copilot-instructions.md`, `.github/instructions/*.instructions.md`, `.github/agents/<NAME>.md`, `.github/skills/<name>/SKILL.md`, `.github/prompts/*.prompt.md`, `.github/hooks/*.json` | Client and IDE support varies by path. `AGENTS.md` is also supported for third-party coding agents. |
| `.github/workflows/copilot-setup-steps.yml` and `copilot-code-review.yml` | Repository only | `.github/workflows/` | Customizes the GitHub Actions runner environment for Copilot cloud agent and Copilot code review. |

## Mapping to `/github-dot-github` templates

The `/github-dot-github` skill divides these paths across three provisioning profiles so repositories stay minimal by default while supporting optional governance controls.

### Core repository templates (Mode 1 and Mode 2)

Installed by `./scripts/init_repo.sh` and idempotently backfilled by `./scripts/retrofit_repo.sh`:

* Governance and review: `.github/CODEOWNERS`, `.github/SECURITY.md`, `.github/CONTRIBUTING.md`, `.github/CODE_OF_CONDUCT.md`, `.github/SUPPORT.md`.
* Issue and PR intake: `.github/PULL_REQUEST_TEMPLATE.md`, `.github/ISSUE_TEMPLATE/config.yml`, `.github/ISSUE_TEMPLATE/bug_report.yml`, `.github/ISSUE_TEMPLATE/feature_request.yml`.
* Automation and maintenance: `.github/dependabot.yml`, `.github/release.yml`, `.github/copilot-instructions.md`.
* Hardened CI/CD workflows: `.github/workflows/enforce-main-source-branch.yml`, `.github/workflows/release-beta.yml`, `.github/workflows/release-production.yml`, `.github/workflows/security-audit.yml`.
* Dual-track release configuration: `release-please-config-beta.json`, `.release-please-manifest-beta.json`, `release-please-config.json`, `.release-please-manifest.json`.

### Optional repository templates

Added when `--include-optional-templates` is passed to `./scripts/init_repo.sh` or selected during interactive prompts:

* `.github/ACCESSIBILITY.md` for public accessibility reporting.
* `.github/FUNDING.yml` for GitHub Sponsors and external sponsorship links.
* `.github/VULNERABILITY_REPORT.yml` for structured private vulnerability intake on public repositories.
* `.github/secret_scanning.yml` for intentional test-fixture path exclusions from secret scanning and push protection.
* `.github/workflows/slsa-l3-watcher.yml` for optional SLSA v1.2 Build Level 3 watcher provenance via `slsa-framework/actions@v0.2.3`.

### Account-level `.github` and `.github-private` templates (Mode 3)

Installed by `./scripts/init_org_dot_github.sh`:

* Public `.github` mode (`--mode public`, requires `--visibility public`): `profile/README.md`, `CODE_OF_CONDUCT.md`, `CONTRIBUTING.md`, `SECURITY.md`, `SUPPORT.md`, `FUNDING.yml`, `PULL_REQUEST_TEMPLATE.md`, `ISSUE_TEMPLATE/config.yml`, `ISSUE_TEMPLATE/bug_report.yml`, `workflow-templates/hardened-ci.yml`, `workflow-templates/hardened-ci.properties.json`, `agents/security-auditor.md`, plus repo-local `.github/CODEOWNERS` and `.github/workflows/security-audit.yml` to govern the `.github` repository itself.
* Private `.github-private` mode (`--mode private`, requires `--visibility private`): `profile/README.md`, `agents/internal-auditor.md`, plus repo-local `.github/CODEOWNERS` and `.github/workflows/security-audit.yml`.

## Verified documentation URLs consulted

Link 0:

* `https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-dot-github-directories-and-repositories`

Depth 1 (direct children of Link 0):

* `https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-readmes`
* `https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-code-owners`
* `https://docs.github.com/en/communities/setting-up-your-project-for-healthy-contributions/adding-a-code-of-conduct-to-your-project`
* `https://docs.github.com/en/communities/setting-up-your-project-for-healthy-contributions/setting-guidelines-for-repository-contributors`
* `https://docs.github.com/en/communities/setting-up-your-project-for-healthy-contributions/adding-support-resources-to-your-project`
* `https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/configure-vulnerability-reporting/add-security-policy`
* `https://docs.github.com/en/communities/setting-up-your-project-for-healthy-contributions/adding-an-accessibility-page-to-your-repository`
* `https://docs.github.com/en/communities/using-templates-to-encourage-useful-issues-and-pull-requests/configuring-issue-templates-for-your-repository`
* `https://docs.github.com/en/communities/using-templates-to-encourage-useful-issues-and-pull-requests/creating-a-pull-request-template-for-your-repository`
* `https://docs.github.com/en/discussions/managing-discussions-for-your-community/creating-discussion-category-forms`
* `https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/displaying-a-sponsor-button-in-your-repository`
* `https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/configure-vulnerability-reporting/configure-for-a-repository`
* `https://docs.github.com/en/code-security/concepts/supply-chain-security/about-the-dependabot-yml-file`
* `https://docs.github.com/en/actions/concepts/workflows-and-actions/workflows`
* `https://docs.github.com/en/repositories/releasing-projects-on-github/automatically-generated-release-notes`
* `https://docs.github.com/en/code-security/how-tos/secure-your-secrets/customize-leak-detection/exclude-folders-and-files`
* `https://docs.github.com/en/copilot/reference/customization-cheat-sheet`
* `https://docs.github.com/en/copilot/how-tos/copilot-on-github/customize-copilot/customize-cloud-agent/customize-the-agent-environment`
* `https://docs.github.com/en/communities/setting-up-your-project-for-healthy-contributions/creating-a-default-community-health-file`
* `https://docs.github.com/en/organizations/collaborating-with-groups-in-organizations/customizing-your-organizations-profile`
* `https://docs.github.com/en/actions/how-tos/reuse-automations/create-workflow-templates`
* `https://docs.github.com/en/copilot/how-tos/administer-copilot/manage-for-organization/prepare-for-custom-agents`
* `https://docs.github.com/en/copilot/how-tos/administer-copilot/manage-for-enterprise/use-managed-settings/get-started`
* `https://docs.github.com/en/copilot/how-tos/administer-copilot/manage-for-enterprise/manage-agents/create-github-private-repo`

Depth 2 (one hop from Depth 1):

* `https://docs.github.com/en/communities/using-templates-to-encourage-useful-issues-and-pull-requests/syntax-for-issue-forms`
* `https://docs.github.com/en/communities/using-templates-to-encourage-useful-issues-and-pull-requests/syntax-for-githubs-form-schema`
* `https://docs.github.com/en/communities/using-templates-to-encourage-useful-issues-and-pull-requests/about-issue-and-pull-request-templates`
* `https://docs.github.com/en/discussions/managing-discussions-for-your-community/syntax-for-discussion-category-forms`
* `https://docs.github.com/en/code-security/how-tos/secure-your-supply-chain/secure-your-dependencies/configure-version-updates`
* `https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/about-rulesets`
