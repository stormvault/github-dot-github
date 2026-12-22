#!/usr/bin/env bash
# Greenfield dual-branch (devel -> main) GitHub repository initializer with hardened CI/CD.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: init_repo.sh [OPTIONS]

Options:
  --dir PATH                     Target directory for the repository (default: .)
  --owner OWNER                  GitHub owner (organization or user; resolved via gh/env/prompt if omitted)
  --repo REPO                    GitHub repository name (default: basename of --dir)
  --visibility public|private    Remote repository visibility (default: public)
  --codeowner USER               GitHub handle for CODEOWNERS and protected Environment reviewer
  --release-type TYPE            release-please release-type (default: simple)
  --initial-version VER          Initial stable release version (default: 0.1.0)
  --require-signatures           Enable commit signature requirement in GitHub Rulesets
  --no-require-signatures        Disable commit signature requirement in GitHub Rulesets (default)
  --allow-actions-pr-creation    Set can_approve_pull_request_reviews=true so GITHUB_TOKEN can open release-please PRs (default: false; requires GitHub App)
  --include-optional-templates   Also install optional governance/SLSA L3 templates
  --skip-remote                  Initialize local repository only (skip GitHub repo creation & API config)
  --non-interactive              Never prompt; rely on flags, env vars, and deterministic defaults
  -h, --help                     Show this help message
EOF
}

update_release_please_config() {
  local config_file="$1"
  local release_type="$2"
  local initial_version="$3"
  local tmp_file
  tmp_file="$(mktemp "${config_file}.tmp.XXXXXX")"
  jq \
    --arg rt "$release_type" \
    --arg iv "$initial_version" \
    '."release-type" = $rt | ."initial-version" = $iv' \
    "$config_file" >"$tmp_file"
  chmod 0644 "$tmp_file"
  mv -f "$tmp_file" "$config_file"
}

main() {
  local target_dir="."
  local owner=""
  local repo=""
  local visibility="public"
  local codeowner=""
  local release_type="simple"
  local initial_version="0.1.0"
  local require_signatures="false"
  local sig_flag_explicit="false"
  local allow_actions_pr_creation="false"
  local include_optional="false"
  local skip_remote="false"
  local non_interactive="false"

  while (( $# > 0 )); do
    case "$1" in
      --dir)
        (( $# >= 2 )) || die "--dir requires a path argument."
        target_dir="$2"
        shift 2
        ;;
      --owner)
        (( $# >= 2 )) || die "--owner requires an argument."
        owner="$2"
        shift 2
        ;;
      --repo)
        (( $# >= 2 )) || die "--repo requires an argument."
        repo="$2"
        shift 2
        ;;
      --visibility)
        (( $# >= 2 )) || die "--visibility requires 'public' or 'private'."
        visibility="$2"
        shift 2
        ;;
      --codeowner)
        (( $# >= 2 )) || die "--codeowner requires an argument."
        codeowner="$2"
        shift 2
        ;;
      --release-type)
        (( $# >= 2 )) || die "--release-type requires an argument."
        release_type="$2"
        shift 2
        ;;
      --initial-version)
        (( $# >= 2 )) || die "--initial-version requires a SemVer version."
        initial_version="$2"
        shift 2
        ;;
      --require-signatures)
        require_signatures="true"
        sig_flag_explicit="true"
        shift
        ;;
      --no-require-signatures)
        require_signatures="false"
        sig_flag_explicit="true"
        shift
        ;;
      --allow-actions-pr-creation)
        allow_actions_pr_creation="true"
        shift
        ;;
      --include-optional-templates)
        include_optional="true"
        shift
        ;;
      --skip-remote)
        skip_remote="true"
        shift
        ;;
      --non-interactive)
        non_interactive="true"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1 (run with --help for usage)"
        ;;
    esac
  done

  case "$visibility" in
    public|private) ;;
    *) die "Invalid --visibility '${visibility}'. Allowed values: public, private." ;;
  esac

  require_cmd git
  require_cmd jq
  require_cmd awk
  if [[ "$skip_remote" != "true" ]]; then
    require_cmd gh "Install GitHub CLI and authenticate with 'gh auth login', or pass --skip-remote."
  fi

  local template_root="${SKILL_ROOT}/templates/repo"
  [[ -d "$template_root" ]] || die "Repository template directory not found: ${template_root}"

  mkdir -p "$target_dir"
  local abs_dir
  abs_dir="$(cd "$target_dir" && pwd -P)"

  if [[ -z "$repo" ]]; then
    repo="$(basename "$abs_dir")"
  fi
  validate_github_handle "$repo" "repository name"

  owner="$(resolve_target_owner "$owner" "$non_interactive")"
  codeowner="$(resolve_codeowner "$codeowner" "$abs_dir")"

  initial_version="${initial_version#v}"
  if [[ ! "$initial_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.][A-Za-z0-9.]+)?$ ]]; then
    die "Invalid --initial-version '${initial_version}': expected SemVer (e.g., 0.1.0)."
  fi
  local initial_beta_version="$initial_version"
  if [[ "$initial_beta_version" != *-beta* ]]; then
    initial_beta_version="${initial_version}-beta.1"
  fi

  if [[ "$non_interactive" != "true" && -t 0 ]]; then
    if [[ "$include_optional" != "true" ]]; then
      if prompt_yes_no "Include optional governance templates (ACCESSIBILITY.md, FUNDING.yml, VULNERABILITY_REPORT.yml, secret_scanning.yml, slsa-l3-watcher.yml)?" "n" "$non_interactive"; then
        include_optional="true"
      fi
    fi
    if [[ "$sig_flag_explicit" != "true" ]]; then
      if check_git_signing_config "$abs_dir" >/dev/null 2>&1; then
        if prompt_yes_no "Local git commit signing detected. Require signed commits in GitHub Rulesets?" "y" "$non_interactive"; then
          require_signatures="true"
        fi
      fi
    fi
  fi

  log_info "Initializing repository ${owner}/${repo} in ${abs_dir} (codeowner: @${codeowner}, visibility: ${visibility})..."

  # 1. Initialize Git repository on 'main' (check target dir directly; never walk up to a parent .git).
  if [[ ! -e "${abs_dir}/.git" ]]; then
    git -C "$abs_dir" init -b main >/dev/null
  else
    if ! git -C "$abs_dir" rev-parse --verify HEAD >/dev/null 2>&1; then
      git -C "$abs_dir" symbolic-ref HEAD refs/heads/main
    else
      if git -C "$abs_dir" show-ref --verify --quiet refs/heads/main; then
        git -C "$abs_dir" checkout main >/dev/null
      else
        git -C "$abs_dir" switch -c main >/dev/null
      fi
    fi
  fi

  # 2. Render core templates (and optional templates when selected).
  export TMPL_OWNER="$owner"
  export TMPL_ORG="$owner"
  export TMPL_REPO="$repo"
  export TMPL_CODEOWNER="$codeowner"
  export TMPL_RELEASE_TYPE="$release_type"
  export TMPL_INITIAL_VERSION="$initial_version"
  export TMPL_INITIAL_BETA_VERSION="$initial_beta_version"
  export TMPL_DEFAULT_BRANCH="devel"

  local -a core_templates=(
    ".github/CODEOWNERS.tmpl:.github/CODEOWNERS"
    ".github/SECURITY.md.tmpl:.github/SECURITY.md"
    ".github/CONTRIBUTING.md.tmpl:.github/CONTRIBUTING.md"
    ".github/CODE_OF_CONDUCT.md.tmpl:.github/CODE_OF_CONDUCT.md"
    ".github/SUPPORT.md.tmpl:.github/SUPPORT.md"
    ".github/PULL_REQUEST_TEMPLATE.md.tmpl:.github/PULL_REQUEST_TEMPLATE.md"
    ".github/ISSUE_TEMPLATE/config.yml.tmpl:.github/ISSUE_TEMPLATE/config.yml"
    ".github/ISSUE_TEMPLATE/bug_report.yml.tmpl:.github/ISSUE_TEMPLATE/bug_report.yml"
    ".github/ISSUE_TEMPLATE/feature_request.yml.tmpl:.github/ISSUE_TEMPLATE/feature_request.yml"
    ".github/dependabot.yml.tmpl:.github/dependabot.yml"
    ".github/release.yml.tmpl:.github/release.yml"
    ".github/copilot-instructions.md.tmpl:.github/copilot-instructions.md"
    ".github/workflows/enforce-main-source-branch.yml:.github/workflows/enforce-main-source-branch.yml"
    ".github/workflows/release-beta.yml:.github/workflows/release-beta.yml"
    ".github/workflows/release-production.yml:.github/workflows/release-production.yml"
    ".github/workflows/security-audit.yml:.github/workflows/security-audit.yml"
    "release-please-config-beta.json:release-please-config-beta.json"
    ".release-please-manifest-beta.json:.release-please-manifest-beta.json"
    "release-please-config.json:release-please-config.json"
    ".release-please-manifest.json:.release-please-manifest.json"
  )

  local -a optional_templates=(
    ".github/ACCESSIBILITY.md.tmpl:.github/ACCESSIBILITY.md"
    ".github/FUNDING.yml.tmpl:.github/FUNDING.yml"
    ".github/VULNERABILITY_REPORT.yml.tmpl:.github/VULNERABILITY_REPORT.yml"
    ".github/secret_scanning.yml.tmpl:.github/secret_scanning.yml"
    ".github/workflows/slsa-l3-watcher.yml.tmpl:.github/workflows/slsa-l3-watcher.yml"
  )

  local pair src_rel dst_rel
  for pair in "${core_templates[@]}"; do
    src_rel="${pair%%:*}"
    dst_rel="${pair#*:}"
    render_template "${template_root}/${src_rel}" "${abs_dir}/${dst_rel}"
    check_unrendered_placeholders "${abs_dir}/${dst_rel}"
  done

  if [[ "$include_optional" == "true" ]]; then
    log_info "Installing optional governance and SLSA L3 watcher templates..."
    for pair in "${optional_templates[@]}"; do
      src_rel="${pair%%:*}"
      dst_rel="${pair#*:}"
      render_template "${template_root}/${src_rel}" "${abs_dir}/${dst_rel}"
      check_unrendered_placeholders "${abs_dir}/${dst_rel}"
    done
  fi

  # Apply release-type and initial-version deterministically into release-please JSON configs.
  update_release_please_config "${abs_dir}/release-please-config.json" "$release_type" "$initial_version"
  update_release_please_config "${abs_dir}/release-please-config-beta.json" "$release_type" "$initial_beta_version"

  # 3. Verify 100% SHA pinning via pin_actions.sh.
  if command -v ratchet >/dev/null 2>&1; then
    if ! "${SCRIPT_DIR}/pin_actions.sh" --dir "$abs_dir" --check; then
      if [[ "$skip_remote" == "true" ]]; then
        die "Unpinned GitHub Actions detected in workflow templates while running with --skip-remote."
      fi
      log_warn "Unpinned actions detected; running pin_actions.sh --pin..."
      "${SCRIPT_DIR}/pin_actions.sh" --dir "$abs_dir" --pin
    fi
  else
    log_warn "'ratchet' not found in PATH; skipping automatic SHA-pin lint. Install via: ${SCRIPT_DIR}/pin_actions.sh --install"
  fi

  # 4. Initial Conventional Commit on 'main'.
  if [[ "$require_signatures" == "true" ]]; then
    check_git_signing_config "$abs_dir" || true
  fi

  git -C "$abs_dir" add -A
  if ! git -C "$abs_dir" diff --cached --quiet; then
    git -C "$abs_dir" commit -m "chore: initialize repository with hardened dual-branch CI/CD" >/dev/null
    log_info "Created initial commit on 'main'."
  else
    log_info "No new changes to commit on 'main'."
  fi

  # 5. Cut 'devel' cleanly from 'main' and make it the active local branch.
  if git -C "$abs_dir" show-ref --verify --quiet refs/heads/devel; then
    git -C "$abs_dir" checkout devel >/dev/null
  else
    git -C "$abs_dir" switch -c devel main >/dev/null
    log_info "Created branch 'devel' from 'main'."
  fi

  # 6. Remote GitHub provisioning & security hardening (unless --skip-remote).
  if [[ "$skip_remote" == "true" ]]; then
    log_info "Local dual-branch initialization complete (--skip-remote)."
    log_info "Next: add SSH origin 'git@github.com:${owner}/${repo}.git', push 'main' and 'devel', set default branch to 'devel', and run configure_github_security.sh."
    log_info "For release-please PR creation: configure a scoped GitHub App (Contents, Issues, and Pull requests: Read and write) via RELEASE_PLEASE_APP_CLIENT_ID + RELEASE_PLEASE_APP_PRIVATE_KEY (repo or org level), or pass --allow-actions-pr-creation."
    exit 0
  fi

  local ssh_url="git@github.com:${owner}/${repo}.git"
  if gh repo view "${owner}/${repo}" >/dev/null 2>&1; then
    log_info "Remote GitHub repository '${owner}/${repo}' already exists; reusing it."
  else
    log_info "Creating remote GitHub repository '${owner}/${repo}' (${visibility})..."
    gh repo create "${owner}/${repo}" "--${visibility}" >/dev/null
  fi

  if git -C "$abs_dir" remote get-url origin >/dev/null 2>&1; then
    git -C "$abs_dir" remote set-url origin "$ssh_url"
  else
    git -C "$abs_dir" remote add origin "$ssh_url"
  fi
  log_info "Configured SSH origin: ${ssh_url}"

  log_info "Pushing 'main' and 'devel' with upstream tracking..."
  git -C "$abs_dir" push -u origin main
  git -C "$abs_dir" push -u origin devel

  log_info "Setting remote default branch to 'devel'..."
  gh repo edit "${owner}/${repo}" --default-branch devel >/dev/null

  local -a sec_args=(
    --dir "$abs_dir"
    --owner "$owner"
    --repo "$repo"
    --codeowner "$codeowner"
  )
  if [[ "$require_signatures" == "true" ]]; then
    sec_args+=(--require-signatures)
  else
    sec_args+=(--no-require-signatures)
  fi
  if [[ "$allow_actions_pr_creation" == "true" ]]; then
    sec_args+=(--allow-actions-pr-creation)
  fi

  log_info "Applying GitHub Actions permissions, Rulesets, and protected Environments..."
  "${SCRIPT_DIR}/configure_github_security.sh" "${sec_args[@]}"

  log_info "Repository '${owner}/${repo}' initialized and hardened successfully (default branch: devel)."
  if [[ "$allow_actions_pr_creation" == "true" ]]; then
    log_info "Next: --allow-actions-pr-creation enabled GITHUB_TOKEN PR creation (CODEOWNERS still guards approvals; GITHUB_TOKEN PRs do not auto-trigger required pull_request checks). For fully automated checks, configure a scoped GitHub App (Contents, Issues, and Pull requests: Read and write) or run verify_security.sh --allow-actions-pr-creation."
  else
    log_info "Next: configure a scoped release-please GitHub App (Contents, Issues, and Pull requests: Read and write) via RELEASE_PLEASE_APP_CLIENT_ID + RELEASE_PLEASE_APP_PRIVATE_KEY (repo or org level), or re-run configure_github_security.sh with --allow-actions-pr-creation."
  fi
}

main "$@"
