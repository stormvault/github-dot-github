#!/usr/bin/env bash
# Shared pure-Bash library for /github-dot-github automation scripts.
# Sourced by scripts/*.sh; performs zero side effects when sourced.

if [[ -n "${_GHDG_COMMON_SH_LOADED:-}" ]]; then
  return 0
fi
_GHDG_COMMON_SH_LOADED=1

# Resolve skill root dynamically relative to this library file.
GHDG_SKILL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export GHDG_SKILL_ROOT

# ---------------------------------------------------------------------------
# Logging & error helpers (always write to stderr so stdout stays parseable)
# ---------------------------------------------------------------------------
_ghdg_color() {
  local code="$1"
  if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then
    printf '\033[%sm' "$code"
  fi
}

log_info() {
  printf '%s[INFO]%s %s\n' "$(_ghdg_color '0;34')" "$(_ghdg_color '0')" "$*" >&2
}

log_warn() {
  printf '%s[WARN]%s %s\n' "$(_ghdg_color '0;33')" "$(_ghdg_color '0')" "$*" >&2
}

log_err() {
  printf '%s[ERROR]%s %s\n' "$(_ghdg_color '0;31')" "$(_ghdg_color '0')" "$*" >&2
}

die() {
  log_err "$*"
  exit 1
}

# ---------------------------------------------------------------------------
# Dependency & validation helpers
# ---------------------------------------------------------------------------
require_cmd() {
  local cmd="$1"
  local hint="${2:-}"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    if [[ -n "$hint" ]]; then
      die "Required command '${cmd}' not found. ${hint}"
    else
      die "Required command '${cmd}' not found in PATH."
    fi
  fi
}

validate_github_handle() {
  local value="$1"
  local label="${2:-identifier}"
  if [[ -z "$value" ]]; then
    die "Invalid ${label}: value cannot be empty."
  fi
  if [[ "$value" == -* || "$value" == *..* || ! "$value" =~ ^[A-Za-z0-9._-]+$ ]]; then
    die "Invalid ${label} '${value}': must match ^[A-Za-z0-9._-]+$ without leading '-' or '..'."
  fi
}

sanitize_slug() {
  local raw="$1"
  local slug
  slug="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
  if [[ -z "$slug" ]]; then
    return 1
  fi
  printf '%s\n' "$slug"
}

# ---------------------------------------------------------------------------
# Identity & remote URL resolution (ZERO hardcoded usernames or orgs)
# ---------------------------------------------------------------------------
resolve_active_user() {
  require_cmd gh "Install GitHub CLI and authenticate with 'gh auth login'."
  local login
  login="$(gh api user --jq '.login' 2>/dev/null || true)"
  if [[ -z "$login" || "$login" == "null" ]]; then
    die "Unable to resolve authenticated GitHub user via 'gh api user'. Run 'gh auth login' or pass explicit identity flags."
  fi
  validate_github_handle "$login" "GitHub user"
  printf '%s\n' "$login"
}

resolve_active_user_id() {
  require_cmd gh "Install GitHub CLI and authenticate with 'gh auth login'."
  local username="${1:-}"
  local user_id
  if [[ -n "$username" ]]; then
    username="${username#@}"
    validate_github_handle "$username" "GitHub user"
    user_id="$(gh api "users/${username}" --jq '.id' 2>/dev/null || true)"
  else
    user_id="$(gh api user --jq '.id' 2>/dev/null || true)"
  fi
  if [[ ! "$user_id" =~ ^[0-9]+$ ]]; then
    die "Unable to resolve numeric GitHub user ID${username:+ for '${username}'}. Verify account name and 'gh auth status'."
  fi
  printf '%s\n' "$user_id"
}

parse_ssh_owner_repo() {
  local url="$1"
  local path=""
  if [[ "$url" =~ ^git@github\.com:([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)$ ]]; then
    path="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
  elif [[ "$url" =~ ^ssh://git@github\.com/([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)$ ]]; then
    path="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
  else
    return 1
  fi
  local owner="${path%%/*}"
  local repo="${path#*/}"
  repo="${repo%.git}"
  if [[ -z "$owner" || -z "$repo" ]]; then
    return 1
  fi
  printf '%s %s\n' "$owner" "$repo"
}

parse_any_github_owner_repo() {
  local url="$1"
  local parsed
  if parsed="$(parse_ssh_owner_repo "$url")"; then
    printf '%s\n' "$parsed"
    return 0
  fi
  if [[ "$url" =~ ^https?://([^/@]+@)?github\.com/([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)/?$ ]]; then
    local owner="${BASH_REMATCH[2]}"
    local repo="${BASH_REMATCH[3]}"
    repo="${repo%.git}"
    if [[ -n "$owner" && -n "$repo" ]]; then
      printf '%s %s\n' "$owner" "$repo"
      return 0
    fi
  fi
  return 1
}

resolve_target_owner() {
  local explicit_owner="${1:-}"
  local non_interactive="${2:-false}"

  if [[ -n "$explicit_owner" ]]; then
    explicit_owner="${explicit_owner#@}"
    validate_github_handle "$explicit_owner" "GitHub owner"
    printf '%s\n' "$explicit_owner"
    return 0
  fi

  if [[ -n "${GITHUB_DEFAULT_OWNER:-}" ]]; then
    local env_owner="${GITHUB_DEFAULT_OWNER#@}"
    validate_github_handle "$env_owner" "GITHUB_DEFAULT_OWNER"
    log_info "Using target owner from \$GITHUB_DEFAULT_OWNER: ${env_owner}"
    printf '%s\n' "$env_owner"
    return 0
  fi

  if ! command -v gh >/dev/null 2>&1; then
    die "Cannot resolve target GitHub owner: pass --owner <OWNER>, set \$GITHUB_DEFAULT_OWNER, or install and authenticate 'gh'."
  fi

  local active_user
  active_user="$(resolve_active_user)"

  local -a candidates=("$active_user")
  local -a labels=("${active_user} (personal)")

  local org_line
  while IFS= read -r org_line; do
    # gh org list outputs one org login per line; trim whitespace and skip blanks/duplicates.
    org_line="$(printf '%s' "$org_line" | awk '{print $1}')"
    if [[ -n "$org_line" && "$org_line" != "$active_user" && "$org_line" =~ ^[A-Za-z0-9._-]+$ ]]; then
      candidates+=("$org_line")
      labels+=("${org_line} (organization)")
    fi
  done < <(gh org list --limit 100 2>/dev/null || true)

  if (( ${#candidates[@]} == 1 )); then
    printf '%s\n' "${candidates[0]}"
    return 0
  fi

  if [[ "$non_interactive" == "true" || ! -t 0 ]]; then
    log_warn "Multiple GitHub owners detected (${candidates[*]}). Defaulting to authenticated user '${active_user}' in non-interactive mode (pass --owner or set GITHUB_DEFAULT_OWNER to select an organization)."
    printf '%s\n' "$active_user"
    return 0
  fi

  printf '\nAvailable GitHub owners:\n' >&2
  local idx
  for idx in "${!labels[@]}"; do
    printf '  %d) %s\n' "$((idx + 1))" "${labels[$idx]}" >&2
  done

  local selection=""
  while true; do
    printf 'Select target GitHub owner [1-%d] (default 1): ' "${#candidates[@]}" >&2
    if ! IFS= read -r selection; then
      die "Aborted while selecting target GitHub owner."
    fi
    if [[ -z "$selection" ]]; then
      selection="1"
    fi
    if [[ "$selection" =~ ^[0-9]+$ ]] && (( selection >= 1 && selection <= ${#candidates[@]} )); then
      printf '%s\n' "${candidates[$((selection - 1))]}"
      return 0
    fi
    log_warn "Invalid selection '${selection}'. Enter a number between 1 and ${#candidates[@]}."
  done
}

resolve_codeowner() {
  local explicit_codeowner="${1:-}"
  local target_dir="${2:-.}"

  if [[ -n "$explicit_codeowner" ]]; then
    explicit_codeowner="${explicit_codeowner#@}"
    validate_github_handle "$explicit_codeowner" "codeowner"
    printf '%s\n' "$explicit_codeowner"
    return 0
  fi

  if command -v gh >/dev/null 2>&1; then
    local login
    login="$(gh api user --jq '.login' 2>/dev/null || true)"
    if [[ -n "$login" && "$login" != "null" && "$login" =~ ^[A-Za-z0-9._-]+$ ]]; then
      printf '%s\n' "$login"
      return 0
    fi
  fi

  if command -v git >/dev/null 2>&1; then
    local gh_user
    gh_user="$(git -C "$target_dir" config --get github.user 2>/dev/null || git config --get github.user 2>/dev/null || true)"
    gh_user="${gh_user#@}"
    if [[ -n "$gh_user" && "$gh_user" =~ ^[A-Za-z0-9._-]+$ ]]; then
      printf '%s\n' "$gh_user"
      return 0
    fi
  fi

  die "Cannot resolve CODEOWNER handle: pass --codeowner <USER>, authenticate with 'gh auth login', or set 'git config github.user'."
}

# ---------------------------------------------------------------------------
# Safe template rendering (pure literal replacement via awk; no sed escaping bugs)
# ---------------------------------------------------------------------------
render_template() {
  local src_file="$1"
  local dest_file="$2"

  if [[ ! -f "$src_file" ]]; then
    die "Template file not found: ${src_file}"
  fi

  mkdir -p "$(dirname "$dest_file")"

  local tmp_file
  tmp_file="$(mktemp "${dest_file}.tmp.XXXXXX")"

  local v_owner="${TMPL_OWNER:-}"
  local v_repo="${TMPL_REPO:-}"
  local v_codeowner="${TMPL_CODEOWNER:-}"
  local v_org="${TMPL_ORG:-${v_owner}}"
  local v_release_type="${TMPL_RELEASE_TYPE:-simple}"
  local v_init_ver="${TMPL_INITIAL_VERSION:-0.1.0}"
  local v_init_beta_ver="${TMPL_INITIAL_BETA_VERSION:-0.1.0-beta.1}"
  local v_default_branch="${TMPL_DEFAULT_BRANCH:-devel}"

  TMPL_OWNER="$v_owner" \
  TMPL_REPO="$v_repo" \
  TMPL_CODEOWNER="$v_codeowner" \
  TMPL_ORG="$v_org" \
  TMPL_RELEASE_TYPE="$v_release_type" \
  TMPL_INITIAL_VERSION="$v_init_ver" \
  TMPL_INITIAL_BETA_VERSION="$v_init_beta_ver" \
  TMPL_DEFAULT_BRANCH="$v_default_branch" \
  awk '
    function replace_all(str, pat, rep,    idx, out, plen) {
      plen = length(pat)
      out = ""
      while ((idx = index(str, pat)) > 0) {
        out = out substr(str, 1, idx - 1) rep
        str = substr(str, idx + plen)
      }
      return out str
    }
    {
      line = $0
      if (index(line, "{{") > 0) {
        line = replace_all(line, "{{OWNER}}", ENVIRON["TMPL_OWNER"])
        line = replace_all(line, "{{REPO}}", ENVIRON["TMPL_REPO"])
        line = replace_all(line, "{{CODEOWNER}}", ENVIRON["TMPL_CODEOWNER"])
        line = replace_all(line, "{{ORG}}", ENVIRON["TMPL_ORG"])
        line = replace_all(line, "{{RELEASE_TYPE}}", ENVIRON["TMPL_RELEASE_TYPE"])
        line = replace_all(line, "{{INITIAL_VERSION}}", ENVIRON["TMPL_INITIAL_VERSION"])
        line = replace_all(line, "{{INITIAL_BETA_VERSION}}", ENVIRON["TMPL_INITIAL_BETA_VERSION"])
        line = replace_all(line, "{{DEFAULT_BRANCH}}", ENVIRON["TMPL_DEFAULT_BRANCH"])
      }
      print line
    }
  ' "$src_file" > "$tmp_file"

  chmod 0644 "$tmp_file"
  mv -f "$tmp_file" "$dest_file"
}

check_unrendered_placeholders() {
  local target_file="$1"
  if grep -Eq '\{\{(OWNER|REPO|CODEOWNER|ORG|RELEASE_TYPE|INITIAL_VERSION|INITIAL_BETA_VERSION|DEFAULT_BRANCH)\}\}' "$target_file"; then
    die "Unrendered template placeholder detected in ${target_file}."
  fi
}

# ---------------------------------------------------------------------------
# Safe ratchet invocation (handles Podman -it wrapper & $PWD mount quirks)
# ---------------------------------------------------------------------------
run_ratchet_safe() {
  local repo_dir="$1"
  shift
  if (( $# < 1 )); then
    die "run_ratchet_safe requires a ratchet subcommand (e.g., lint, pin, update)."
  fi
  require_cmd ratchet "Install sethvargo/ratchet v0.12.0 via: ${GHDG_SKILL_ROOT}/scripts/pin_actions.sh --install"

  local abs_dir
  abs_dir="$(cd "$repo_dir" && pwd)"

  local out_tmp err_tmp
  out_tmp="$(mktemp)"
  err_tmp="$(mktemp)"

  local rc=0
  (
    cd "$abs_dir"
    ratchet "$@" </dev/null >"$out_tmp" 2>"$err_tmp"
  ) || rc=$?

  # Strip trailing CR characters emitted by PTY/container wrappers while preserving real output.
  if [[ -s "$out_tmp" ]]; then
    tr -d '\r' <"$out_tmp"
  fi
  if [[ -s "$err_tmp" ]]; then
    tr -d '\r' <"$err_tmp" | grep -v 'The input device is not a TTY' >&2 || true
  fi

  rm -f "$out_tmp" "$err_tmp"
  return "$rc"
}

# ---------------------------------------------------------------------------
# Interactive & Git helpers
# ---------------------------------------------------------------------------
prompt_yes_no() {
  local prompt="$1"
  local default_ans="${2:-y}"
  local non_interactive="${3:-false}"

  if [[ "$non_interactive" == "true" || ! -t 0 ]]; then
    [[ "$default_ans" =~ ^[Yy]$ ]]
    return $?
  fi

  local suffix="[Y/n]"
  if [[ "$default_ans" =~ ^[Nn]$ ]]; then
    suffix="[y/N]"
  fi

  local reply=""
  printf '%s %s ' "$prompt" "$suffix" >&2
  if ! IFS= read -r reply; then
    [[ "$default_ans" =~ ^[Yy]$ ]]
    return $?
  fi
  if [[ -z "$reply" ]]; then
    reply="$default_ans"
  fi
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

ensure_clean_worktree() {
  local repo_dir="$1"
  if ! git -C "$repo_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    die "Directory is not a Git repository: ${repo_dir}"
  fi
  if [[ -n "$(git -C "$repo_dir" status --porcelain)" ]]; then
    die "Working tree in '${repo_dir}' is dirty. Commit, stash, or discard changes before proceeding."
  fi
}

check_git_signing_config() {
  local repo_dir="$1"
  local gpgsign
  gpgsign="$(git -C "$repo_dir" config --get commit.gpgsign 2>/dev/null || git config --get commit.gpgsign 2>/dev/null || true)"
  if [[ "$gpgsign" != "true" ]]; then
    log_warn "Local git commit signing ('commit.gpgsign=true') is not enabled."
    log_warn "If 'required_signatures' is enabled in GitHub Rulesets, unsigned commits on PR head branches will block merges (even squash merges)."
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Shared GitHub Actions Permissions REST API helper (verified schemas)
# ---------------------------------------------------------------------------
apply_repo_actions_permissions() {
  local owner="$1"
  local repo="$2"
  local is_private="$3"
  local allow_actions_pr_creation="${4:-false}"

  require_cmd gh
  require_cmd jq

  if [[ "$allow_actions_pr_creation" != "true" && "$allow_actions_pr_creation" != "false" ]]; then
    die "Invalid allow_actions_pr_creation value '${allow_actions_pr_creation}': expected 'true' or 'false'."
  fi

  log_info "Configuring Actions general permissions (sha_pinning_required=true) on ${owner}/${repo}..."
  jq -n '{enabled: true, allowed_actions: "all", sha_pinning_required: true}' \
    | gh api -X PUT "repos/${owner}/${repo}/actions/permissions" --input - >/dev/null

  if [[ "$allow_actions_pr_creation" == "true" ]]; then
    log_info "Configuring Actions workflow default permissions (read-only, can_approve_pull_request_reviews=true via --allow-actions-pr-creation) on ${owner}/${repo}..."
    log_warn "Opt-in --allow-actions-pr-creation enabled: GITHUB_TOKEN may create PRs while CODEOWNERS (require_code_owner_review=true) still guards PR approvals. Note that GITHUB_TOKEN-created PRs do not auto-trigger pull_request workflows (recursion guard)."
  else
    log_info "Configuring Actions workflow default permissions (read-only, can_approve_pull_request_reviews=false; blocks GITHUB_TOKEN PR creation and approval) on ${owner}/${repo}..."
  fi
  local wf_err
  wf_err="$(mktemp)"
  if ! jq -n --argjson can_approve "$allow_actions_pr_creation" \
        '{default_workflow_permissions: "read", can_approve_pull_request_reviews: $can_approve}' \
      | gh api -X PUT "repos/${owner}/${repo}/actions/permissions/workflow" --input - >/dev/null 2>"$wf_err"; then
    if grep -qiE '409|organization|locked|disabled' "$wf_err"; then
      if [[ "$allow_actions_pr_creation" == "true" ]]; then
        log_warn "Could not enable can_approve_pull_request_reviews=true on ${owner}/${repo} (likely locked by organization policy): $(tr '\n' ' ' <"$wf_err"). Enable 'Allow GitHub Actions to create and approve pull requests' in organization Actions settings, or configure a scoped release-please GitHub App (Contents, Issues, Pull requests: Read and write)."
      else
        log_warn "Could not update workflow permissions on ${owner}/${repo} (likely locked by organization policy): $(tr '\n' ' ' <"$wf_err")"
      fi
    else
      local msg
      msg="$(cat "$wf_err")"
      rm -f "$wf_err"
      die "Failed to configure Actions workflow permissions on ${owner}/${repo}: ${msg}"
    fi
  fi
  rm -f "$wf_err"

  if [[ "$is_private" == "true" ]]; then
    log_info "Configuring private-repo fork PR workflow policy on ${owner}/${repo}..."
    jq -n '{
      run_workflows_from_fork_pull_requests: false,
      send_write_tokens_to_workflows: false,
      send_secrets_and_variables: false,
      require_approval_for_fork_pr_workflows: true
    }' | gh api -X PUT "repos/${owner}/${repo}/actions/permissions/fork-pr-workflows-private-repos" --input - >/dev/null
  else
    log_info "Configuring public-repo fork PR contributor approval (all_external_contributors) on ${owner}/${repo}..."
    jq -n '{approval_policy: "all_external_contributors"}' \
      | gh api -X PUT "repos/${owner}/${repo}/actions/permissions/fork-pr-contributor-approval" --input - >/dev/null
  fi
}
