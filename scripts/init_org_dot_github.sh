#!/usr/bin/env bash
# Provision an organization or user special '.github' (public) or '.github-private' (private) repository.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: init_org_dot_github.sh [OPTIONS]

Options:
  --dir PATH                   Target local directory (default: .)
  --owner OWNER                GitHub organization or user owner (resolved via gh/env/prompt if omitted)
  --mode public|private        Special repo mode: 'public' (.github) or 'private' (.github-private) (default: public)
  --codeowner USER             GitHub handle for self-repo .github/CODEOWNERS
  --visibility public|private  Must strictly match --mode ('public' for .github; 'private' for .github-private;
                               'internal' is explicitly rejected per GitHub member-only profile requirements)
  --skip-remote                Initialize local repository only (skip remote creation, push, and API config)
  --non-interactive            Never prompt; rely on flags, env vars, and deterministic defaults
  -h, --help                   Show this help message
EOF
}

main() {
  local target_dir="."
  local owner=""
  local mode="public"
  local codeowner=""
  local visibility=""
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
      --mode)
        (( $# >= 2 )) || die "--mode requires 'public' or 'private'."
        mode="$2"
        shift 2
        ;;
      --codeowner)
        (( $# >= 2 )) || die "--codeowner requires an argument."
        codeowner="$2"
        shift 2
        ;;
      --visibility)
        (( $# >= 2 )) || die "--visibility requires 'public' or 'private'."
        visibility="$2"
        shift 2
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

  local repo_name="" tmpl_subdir="" is_private="false"
  case "$mode" in
    public)
      repo_name=".github"
      tmpl_subdir="dot-github"
      is_private="false"
      if [[ -z "$visibility" ]]; then
        visibility="public"
      elif [[ "$visibility" != "public" ]]; then
        die "Invalid visibility '${visibility}' for --mode public: GitHub requires the '.github' repository to have '--visibility public' for default community health files and public org profile/README.md."
      fi
      ;;
    private)
      repo_name=".github-private"
      tmpl_subdir="dot-github-private"
      is_private="true"
      if [[ -z "$visibility" ]]; then
        visibility="private"
      elif [[ "$visibility" != "private" ]]; then
        die "Invalid visibility '${visibility}' for --mode private: GitHub requires '.github-private' to have '--visibility private' ('internal' and 'public' are explicitly unsupported for member-only org profile/README.md)."
      fi
      ;;
    *)
      die "Invalid --mode '${mode}'. Allowed values: public, private."
      ;;
  esac

  require_cmd git
  require_cmd jq
  require_cmd awk
  if [[ "$skip_remote" != "true" ]]; then
    require_cmd gh "Install GitHub CLI and authenticate with 'gh auth login', or pass --skip-remote."
  fi

  local org_tmpl_root="${SKILL_ROOT}/templates/org/${tmpl_subdir}"
  local repo_tmpl_root="${SKILL_ROOT}/templates/repo"
  [[ -d "$org_tmpl_root" ]] || die "Org template directory not found: ${org_tmpl_root}"
  [[ -d "$repo_tmpl_root" ]] || die "Repo template directory not found: ${repo_tmpl_root}"

  mkdir -p "$target_dir"
  local abs_dir
  abs_dir="$(cd "$target_dir" && pwd -P)"

  owner="$(resolve_target_owner "$owner" "$non_interactive")"
  codeowner="$(resolve_codeowner "$codeowner" "$abs_dir")"

  log_info "Initializing special repository ${owner}/${repo_name} (mode=${mode}, visibility=${visibility}, codeowner=@${codeowner}) in ${abs_dir}..."

  # 1. Initialize Git repository on 'main' (check target dir directly; never walk up to a parent .git).
  if [[ ! -e "${abs_dir}/.git" ]]; then
    git -C "$abs_dir" init -b main >/dev/null
  else
    if ! git -C "$abs_dir" rev-parse --verify HEAD >/dev/null 2>&1; then
      git -C "$abs_dir" symbolic-ref HEAD refs/heads/main
    elif git -C "$abs_dir" show-ref --verify --quiet refs/heads/main; then
      git -C "$abs_dir" checkout main >/dev/null
    else
      git -C "$abs_dir" switch -c main >/dev/null
    fi
  fi

  # 2. Render org special-repo templates.
  export TMPL_OWNER="$owner"
  export TMPL_ORG="$owner"
  export TMPL_REPO="$repo_name"
  export TMPL_CODEOWNER="$codeowner"
  export TMPL_RELEASE_TYPE="simple"
  export TMPL_INITIAL_VERSION="0.1.0"
  export TMPL_INITIAL_BETA_VERSION="0.1.0-beta.1"
  export TMPL_DEFAULT_BRANCH="main"

  local src_file rel_path dst_rel dst_path
  while IFS= read -r -d '' src_file; do
    rel_path="${src_file#"${org_tmpl_root}/"}"
    dst_rel="${rel_path%.tmpl}"
    dst_path="${abs_dir}/${dst_rel}"
    render_template "$src_file" "$dst_path"
    check_unrendered_placeholders "$dst_path"
    log_info "Rendered: ${dst_rel}"
  done < <(find "$org_tmpl_root" -type f -print0 | sort -z)

  # 3. Install self-governance (.github/CODEOWNERS + security-audit.yml) for the special repo itself.
  render_template "${repo_tmpl_root}/.github/CODEOWNERS.tmpl" "${abs_dir}/.github/CODEOWNERS"
  check_unrendered_placeholders "${abs_dir}/.github/CODEOWNERS"
  log_info "Rendered: .github/CODEOWNERS"

  render_template "${repo_tmpl_root}/.github/workflows/security-audit.yml" "${abs_dir}/.github/workflows/security-audit.yml"
  check_unrendered_placeholders "${abs_dir}/.github/workflows/security-audit.yml"
  log_info "Rendered: .github/workflows/security-audit.yml"

  # 4. Verify workflow SHA pinning with ratchet.
  if command -v ratchet >/dev/null 2>&1; then
    "${SCRIPT_DIR}/pin_actions.sh" --dir "$abs_dir" --check
    if [[ -f "${abs_dir}/workflow-templates/hardened-ci.yml" ]]; then
      "${SCRIPT_DIR}/pin_actions.sh" --dir "$abs_dir" --check "workflow-templates/hardened-ci.yml"
    fi
  else
    log_warn "'ratchet' not found in PATH; install via: ${SCRIPT_DIR}/pin_actions.sh --install"
  fi

  # 5. Initial commit on 'main'.
  git -C "$abs_dir" add -A
  if ! git -C "$abs_dir" diff --cached --quiet; then
    git -C "$abs_dir" commit -m "chore: initialize ${repo_name} organization repository (${mode})" >/dev/null
    log_info "Committed initial files to 'main'."
  fi

  # 6. Remote creation, SSH push, and Actions permissions hardening (unless --skip-remote).
  if [[ "$skip_remote" == "true" ]]; then
    log_info "Local ${repo_name} repository initialized (--skip-remote)."
    exit 0
  fi

  local ssh_url="git@github.com:${owner}/${repo_name}.git"
  if gh repo view "${owner}/${repo_name}" >/dev/null 2>&1; then
    log_info "Remote repository '${owner}/${repo_name}' already exists; reusing it."
  else
    log_info "Creating remote repository '${owner}/${repo_name}' (${visibility})..."
    gh repo create "${owner}/${repo_name}" "--${visibility}" >/dev/null
  fi

  if git -C "$abs_dir" remote get-url origin >/dev/null 2>&1; then
    git -C "$abs_dir" remote set-url origin "$ssh_url"
  else
    git -C "$abs_dir" remote add origin "$ssh_url"
  fi
  log_info "Configured SSH origin: ${ssh_url}"

  log_info "Pushing 'main' to ${ssh_url}..."
  git -C "$abs_dir" push -u origin main

  apply_repo_actions_permissions "$owner" "$repo_name" "$is_private"

  log_info "Special repository '${owner}/${repo_name}' (${visibility}) provisioned and hardened successfully."
}

main "$@"
