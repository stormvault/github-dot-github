#!/usr/bin/env bash
# Idempotently audit and retrofit an existing Git repository with hardened dual-branch CI/CD.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: retrofit_repo.sh [OPTIONS]

Options:
  --dir PATH                 Existing repository directory to audit & retrofit (default: .)
  --codeowner USER           GitHub handle for CODEOWNERS and protected Environment reviewer
  --apply-github-settings    Apply remote GitHub Actions perms, Rulesets, and Environments
  --require-signatures         Enable commit signature requirement when applying GitHub settings
  --no-require-signatures      Disable commit signature requirement when applying GitHub settings (default)
  --allow-actions-pr-creation  Set can_approve_pull_request_reviews=true when applying GitHub settings (default: false; requires GitHub App)
  --force                      Overwrite existing .github/ and release-please files instead of preserving them
  --non-interactive          Never prompt; apply SSH conversion and defaults automatically
  -h, --help                 Show this help message
EOF
}

detect_latest_stable_tag() {
  local abs_dir="$1"
  local tag
  while IFS= read -r tag; do
    if [[ "$tag" =~ ^v?([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
      return 0
    fi
  done < <(git -C "$abs_dir" tag --merged main --sort=-version:refname 2>/dev/null || true)
  return 1
}

main() {
  local target_dir="."
  local codeowner=""
  local apply_github_settings="false"
  local require_signatures="false"
  local allow_actions_pr_creation="false"
  local force="false"
  local non_interactive="false"

  while (( $# > 0 )); do
    case "$1" in
      --dir)
        (( $# >= 2 )) || die "--dir requires a path argument."
        target_dir="$2"
        shift 2
        ;;
      --codeowner)
        (( $# >= 2 )) || die "--codeowner requires an argument."
        codeowner="$2"
        shift 2
        ;;
      --apply-github-settings)
        apply_github_settings="true"
        shift
        ;;
      --require-signatures)
        require_signatures="true"
        shift
        ;;
      --no-require-signatures)
        require_signatures="false"
        shift
        ;;
      --allow-actions-pr-creation)
        allow_actions_pr_creation="true"
        shift
        ;;
      --force)
        force="true"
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

  require_cmd git
  require_cmd jq
  require_cmd awk
  if [[ "$apply_github_settings" == "true" ]]; then
    require_cmd gh "Install GitHub CLI and authenticate with 'gh auth login'."
  fi

  local template_root="${SKILL_ROOT}/templates/repo"
  [[ -d "$template_root" ]] || die "Repository template directory not found: ${template_root}"

  [[ -d "$target_dir" ]] || die "Target directory does not exist: ${target_dir}"
  local abs_dir
  abs_dir="$(cd "$target_dir" && pwd -P)"

  local repo_top=""
  repo_top="$(git -C "$abs_dir" rev-parse --show-toplevel 2>/dev/null || true)"
  if [[ -z "$repo_top" ]]; then
    die "Directory '${abs_dir}' is not an existing Git repository. Use init_repo.sh for greenfield repositories."
  fi
  if [[ "$repo_top" != "$abs_dir" ]]; then
    die "Directory '${abs_dir}' is not a Git repository root (top-level is '${repo_top}'). Refusing to mutate parent repository; pass the repository root or run init_repo.sh for a new repository."
  fi

  # 1. Audit and normalize origin remote to SSH.
  local owner="" repo="" origin_url=""
  origin_url="$(git -C "$abs_dir" remote get-url origin 2>/dev/null || true)"

  if [[ -n "$origin_url" ]]; then
    local parsed_owner="" parsed_repo=""
    if read -r parsed_owner parsed_repo < <(parse_ssh_owner_repo "$origin_url" || true) && [[ -n "$parsed_owner" && -n "$parsed_repo" ]]; then
      owner="$parsed_owner"
      repo="$parsed_repo"
      log_info "SSH origin verified: ${origin_url}"
    elif read -r parsed_owner parsed_repo < <(parse_any_github_owner_repo "$origin_url" || true) && [[ -n "$parsed_owner" && -n "$parsed_repo" ]]; then
      owner="$parsed_owner"
      repo="$parsed_repo"
      local ssh_url="git@github.com:${owner}/${repo}.git"
      log_warn "Non-SSH GitHub origin detected: ${origin_url}"
      if prompt_yes_no "Convert 'origin' remote to SSH (${ssh_url})?" "y" "$non_interactive"; then
        git -C "$abs_dir" remote set-url origin "$ssh_url"
        log_info "Converted 'origin' remote to SSH: ${ssh_url}"
      else
        log_warn "Keeping existing non-SSH origin (verify_security.sh requires SSH origin)."
      fi
    else
      log_warn "Origin remote '${origin_url}' is not a recognized GitHub URL; skipping SSH conversion."
    fi
  else
    log_warn "No 'origin' remote configured in '${abs_dir}'."
  fi

  if [[ -z "$owner" ]]; then
    owner="$(resolve_target_owner "" "$non_interactive")"
  fi
  if [[ -z "$repo" ]]; then
    repo="$(basename "$abs_dir")"
  fi
  validate_github_handle "$owner" "GitHub owner"
  validate_github_handle "$repo" "GitHub repository"

  codeowner="$(resolve_codeowner "$codeowner" "$abs_dir")"

  # 2. Ensure both 'main' and 'devel' local branches exist.
  if ! git -C "$abs_dir" rev-parse --verify HEAD >/dev/null 2>&1; then
    log_warn "Repository has no commits yet; setting HEAD to 'main'."
    git -C "$abs_dir" symbolic-ref HEAD refs/heads/main
  else
    if ! git -C "$abs_dir" show-ref --verify --quiet refs/heads/main; then
      if git -C "$abs_dir" show-ref --verify --quiet refs/remotes/origin/main; then
        git -C "$abs_dir" branch main origin/main
        log_info "Created local 'main' branch tracking origin/main."
      else
        git -C "$abs_dir" branch main HEAD
        log_info "Created local 'main' branch at current HEAD."
      fi
    else
      log_info "Local 'main' branch present."
    fi

    if ! git -C "$abs_dir" show-ref --verify --quiet refs/heads/devel; then
      if git -C "$abs_dir" show-ref --verify --quiet refs/remotes/origin/devel; then
        git -C "$abs_dir" branch devel origin/devel
        log_info "Created local 'devel' branch tracking origin/devel."
      else
        git -C "$abs_dir" branch devel main
        log_info "Created local 'devel' branch from 'main'."
      fi
    else
      log_info "Local 'devel' branch present."
    fi
  fi

  # 3. Idempotently install missing governance, CI/CD, and release-please files.
  export TMPL_OWNER="$owner"
  export TMPL_ORG="$owner"
  export TMPL_REPO="$repo"
  export TMPL_CODEOWNER="$codeowner"
  export TMPL_RELEASE_TYPE="simple"
  export TMPL_INITIAL_VERSION="0.1.0"
  export TMPL_INITIAL_BETA_VERSION="0.1.0-beta.1"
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

  local existing_stable_ver=""
  if git -C "$abs_dir" show-ref --verify --quiet refs/heads/main; then
    existing_stable_ver="$(detect_latest_stable_tag "$abs_dir" || true)"
  fi

  local installed_count=0 preserved_count=0
  local pair src_rel dst_rel dst_path
  for pair in "${core_templates[@]}"; do
    src_rel="${pair%%:*}"
    dst_rel="${pair#*:}"
    dst_path="${abs_dir}/${dst_rel}"

    if [[ -e "$dst_path" && "$force" != "true" ]]; then
      log_info "Preserving existing file: ${dst_rel} (pass --force to overwrite)"
      preserved_count=$((preserved_count + 1))
      continue
    fi

    render_template "${template_root}/${src_rel}" "$dst_path"
    check_unrendered_placeholders "$dst_path"

    if [[ -n "$existing_stable_ver" ]] && [[ "$dst_rel" == ".release-please-manifest.json" || "$dst_rel" == ".release-please-manifest-beta.json" ]]; then
      local tmp_manifest
      tmp_manifest="$(mktemp "${dst_path}.tmp.XXXXXX")"
      jq -n --arg v "$existing_stable_ver" '{ ".": $v }' >"$tmp_manifest"
      chmod 0644 "$tmp_manifest"
      mv -f "$tmp_manifest" "$dst_path"
      log_info "Bootstrapped ${dst_rel} with existing stable version '${existing_stable_ver}'."
    fi

    log_info "Installed: ${dst_rel}"
    installed_count=$((installed_count + 1))
  done

  # 4. Run ratchet workflow SHA-pin verification (and pin if unpinned legacy workflows exist).
  if command -v ratchet >/dev/null 2>&1; then
    if ! "${SCRIPT_DIR}/pin_actions.sh" --dir "$abs_dir" --check; then
      log_warn "Unpinned action references found in existing workflows."
      if prompt_yes_no "Run 'pin_actions.sh --pin' to pin existing workflow actions to commit SHAs?" "y" "$non_interactive"; then
        if ! "${SCRIPT_DIR}/pin_actions.sh" --dir "$abs_dir" --pin; then
          log_warn "Automatic pinning failed (for example, offline or rate-limited). Run '${SCRIPT_DIR}/pin_actions.sh --dir \"${abs_dir}\" --pin' when online."
        fi
      fi
    fi
  else
    log_warn "'ratchet' not found in PATH; install via: ${SCRIPT_DIR}/pin_actions.sh --install"
  fi

  # 5. Optionally apply GitHub remote security configuration.
  if [[ "$apply_github_settings" == "true" ]]; then
    log_info "Applying GitHub remote security settings to ${owner}/${repo}..."
    if git -C "$abs_dir" ls-remote --exit-code --heads origin devel >/dev/null 2>&1; then
      log_info "Setting remote default branch to 'devel'..."
      gh repo edit "${owner}/${repo}" --default-branch devel >/dev/null
    else
      log_warn "Remote branch 'origin/devel' does not exist yet; push 'devel' then run: gh repo edit '${owner}/${repo}' --default-branch devel"
    fi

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
    "${SCRIPT_DIR}/configure_github_security.sh" "${sec_args[@]}"
  elif [[ "$allow_actions_pr_creation" == "true" ]]; then
    log_warn "--allow-actions-pr-creation was passed without --apply-github-settings; remote GitHub Actions permissions were not modified."
  fi

  log_info "Retrofit summary for ${owner}/${repo}: ${installed_count} file(s) installed, ${preserved_count} existing file(s) preserved."
  if [[ "$apply_github_settings" == "true" && "$allow_actions_pr_creation" == "true" ]]; then
    log_info "Next: inspect 'git -C \"${abs_dir}\" status', commit your changes, push 'main' & 'devel', and run verify_security.sh --allow-actions-pr-creation (note: GITHUB_TOKEN PRs do not auto-trigger required pull_request checks; configure a scoped GitHub App with Contents, Issues, and Pull requests: Read and write for fully automated checks)."
  else
    log_info "Next: inspect 'git -C \"${abs_dir}\" status', commit your changes, push 'main' & 'devel', configure a scoped release-please GitHub App (Contents, Issues, and Pull requests: Read and write; RELEASE_PLEASE_APP_CLIENT_ID + RELEASE_PLEASE_APP_PRIVATE_KEY at repo or org level) or re-run with --apply-github-settings --allow-actions-pr-creation, and run verify_security.sh."
  fi
}

main "$@"
