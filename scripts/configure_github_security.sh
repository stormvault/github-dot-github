#!/usr/bin/env bash
# Idempotently configure GitHub repository Actions permissions, Rulesets, and Environments.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

readonly GITHUB_ACTIONS_APP_ID=15368
readonly ADMIN_REPO_ROLE_ID=5

usage() {
  cat <<'EOF'
Usage: configure_github_security.sh [OPTIONS]

Options:
  --dir PATH                 Repository directory used to infer owner/repo from origin (default: .)
  --owner OWNER              GitHub repository owner (org or user)
  --repo REPO                GitHub repository name
  --codeowner USER           GitHub user handle for protected Environment reviewer (default: active gh user)
  --require-signatures         Enable 'required_signatures' rule on main and devel Rulesets
  --no-require-signatures      Disable 'required_signatures' rule on main and devel Rulesets (default)
  --strict-no-bypass           Set bypass_actors to [] instead of allowing Repository Admin (role 5) bypass
  --allow-actions-pr-creation  Set can_approve_pull_request_reviews=true so GITHUB_TOKEN can open release-please PRs (default: false; requires GitHub App)
  -h, --help                   Show this help message
EOF
}

build_bypass_actors_json() {
  local strict_no_bypass="$1"
  if [[ "$strict_no_bypass" == "true" ]]; then
    printf '[]\n'
  else
    jq -n --argjson role_id "$ADMIN_REPO_ROLE_ID" '[{
      actor_id: $role_id,
      actor_type: "RepositoryRole",
      bypass_mode: "always"
    }]'
  fi
}

build_protect_main_payload() {
  local require_signatures="$1"
  local bypass_json="$2"
  jq -n \
    --argjson require_sig "$require_signatures" \
    --argjson bypass "$bypass_json" \
    --argjson app_id "$GITHUB_ACTIONS_APP_ID" '
    {
      name: "protect-main",
      target: "branch",
      enforcement: "active",
      conditions: {
        ref_name: {
          include: ["refs/heads/main"],
          exclude: []
        }
      },
      bypass_actors: $bypass,
      rules: (
        [
          { type: "deletion" },
          { type: "non_fast_forward" }
        ]
        + (if $require_sig then [{ type: "required_signatures" }] else [] end)
        + [
          {
            type: "pull_request",
            parameters: {
              required_approving_review_count: 1,
              dismiss_stale_reviews_on_push: true,
              require_code_owner_review: true,
              require_last_push_approval: false,
              required_review_thread_resolution: true,
              allowed_merge_methods: ["merge", "squash"]
            }
          },
          {
            type: "required_status_checks",
            parameters: {
              strict_required_status_checks_policy: true,
              do_not_enforce_on_create: false,
              required_status_checks: [
                { context: "enforce-main-source-branch", integration_id: $app_id },
                { context: "workflow-security-audit", integration_id: $app_id }
              ]
            }
          }
        ]
      )
    }'
}

build_protect_devel_payload() {
  local require_signatures="$1"
  local bypass_json="$2"
  jq -n \
    --argjson require_sig "$require_signatures" \
    --argjson bypass "$bypass_json" \
    --argjson app_id "$GITHUB_ACTIONS_APP_ID" '
    {
      name: "protect-devel",
      target: "branch",
      enforcement: "active",
      conditions: {
        ref_name: {
          include: ["refs/heads/devel"],
          exclude: []
        }
      },
      bypass_actors: $bypass,
      rules: (
        [
          { type: "deletion" },
          { type: "non_fast_forward" }
        ]
        + (if $require_sig then [{ type: "required_signatures" }] else [] end)
        + [
          {
            type: "pull_request",
            parameters: {
              required_approving_review_count: 1,
              dismiss_stale_reviews_on_push: true,
              require_code_owner_review: true,
              require_last_push_approval: false,
              required_review_thread_resolution: true,
              allowed_merge_methods: ["squash", "merge", "rebase"]
            }
          },
          {
            type: "required_status_checks",
            parameters: {
              strict_required_status_checks_policy: true,
              do_not_enforce_on_create: false,
              required_status_checks: [
                { context: "workflow-security-audit", integration_id: $app_id }
              ]
            }
          }
        ]
      )
    }'
}

build_protect_tags_payload() {
  local bypass_json="$1"
  jq -n \
    --argjson bypass "$bypass_json" '
    {
      name: "protect-release-tags",
      target: "tag",
      enforcement: "active",
      conditions: {
        ref_name: {
          include: ["refs/tags/v*"],
          exclude: []
        }
      },
      bypass_actors: $bypass,
      rules: [
        { type: "deletion" },
        { type: "update" }
      ]
    }'
}

upsert_ruleset() {
  local owner="$1"
  local repo="$2"
  local is_private="$3"
  local ruleset_name="$4"
  local payload="$5"
  local existing_rulesets_json="$6"

  local existing_id=""
  existing_id="$(jq -r --arg name "$ruleset_name" '(. // []) | map(select(.name == $name)) | .[0].id // empty' <<<"$existing_rulesets_json")"

  local method="POST"
  local endpoint="repos/${owner}/${repo}/rulesets"
  if [[ -n "$existing_id" && "$existing_id" =~ ^[0-9]+$ ]]; then
    method="PUT"
    endpoint="repos/${owner}/${repo}/rulesets/${existing_id}"
    log_info "Updating existing ruleset '${ruleset_name}' (id=${existing_id}) on ${owner}/${repo}..."
  else
    log_info "Creating ruleset '${ruleset_name}' on ${owner}/${repo}..."
  fi

  local err_file
  err_file="$(mktemp)"
  if ! printf '%s\n' "$payload" | gh api -X "$method" "$endpoint" --input - >/dev/null 2>"$err_file"; then
    local err_msg
    err_msg="$(cat "$err_file")"
    rm -f "$err_file"
    if [[ "$is_private" == "true" ]] && grep -qiE '403|Upgrade to GitHub Pro|plan|public to enable' <<<"$err_msg"; then
      log_warn "Ruleset '${ruleset_name}' skipped: GitHub Free private repositories do not support Repository Rulesets (requires GitHub Pro, Team, Enterprise, or public visibility)."
      return 2
    fi
    die "Failed to ${method} ruleset '${ruleset_name}' on ${owner}/${repo}: ${err_msg}"
  fi
  rm -f "$err_file"
  return 0
}

configure_environment() {
  local owner="$1"
  local repo="$2"
  local is_private="$3"
  local env_name="$4"
  local allowed_branch="$5"
  local reviewer_id="$6"

  log_info "Configuring protected Environment '${env_name}' (branch: ${allowed_branch}) on ${owner}/${repo}..."

  local env_payload
  env_payload="$(jq -n --argjson rid "$reviewer_id" '{
    wait_timer: 0,
    prevent_self_review: false,
    reviewers: [{ type: "User", id: $rid }],
    deployment_branch_policy: {
      protected_branches: false,
      custom_branch_policies: true
    }
  }')"

  local err_file
  err_file="$(mktemp)"
  if ! printf '%s\n' "$env_payload" | gh api -X PUT "repos/${owner}/${repo}/environments/${env_name}" --input - >/dev/null 2>"$err_file"; then
    local err_msg
    err_msg="$(cat "$err_file")"
    if [[ "$is_private" == "true" ]] && grep -qiE '403|422|Enterprise|Pro|plan|reviewer|protection' <<<"$err_msg"; then
      log_warn "Environment '${env_name}' required reviewers/wait_timer gated on private repo (requires GitHub Enterprise). Retrying with custom deployment branch policy only..."
      local fallback_payload
      fallback_payload="$(jq -n '{
        deployment_branch_policy: {
          protected_branches: false,
          custom_branch_policies: true
        }
      }')"
      if ! printf '%s\n' "$fallback_payload" | gh api -X PUT "repos/${owner}/${repo}/environments/${env_name}" --input - >/dev/null 2>"$err_file"; then
        local fb_msg
        fb_msg="$(cat "$err_file")"
        rm -f "$err_file"
        if grep -qiE '403|422|Pro|Team|Enterprise|plan' <<<"$fb_msg"; then
          log_warn "Environment '${env_name}' skipped due to GitHub plan restrictions on private repository: ${fb_msg}"
          return 2
        fi
        die "Failed to configure environment '${env_name}' on ${owner}/${repo}: ${fb_msg}"
      fi
    else
      rm -f "$err_file"
      die "Failed to configure environment '${env_name}' on ${owner}/${repo}: ${err_msg}"
    fi
  fi
  rm -f "$err_file"

  # Idempotently create deployment branch policy (avoids HTTP 303 See Other if already present).
  local policies_json
  policies_json="$(gh api "repos/${owner}/${repo}/environments/${env_name}/deployment-branch-policies" 2>/dev/null || printf '{"branch_policies":[]}')"

  local exists
  exists="$(jq -r --arg b "$allowed_branch" '(.branch_policies // []) | any(.name == $b and (.type // "branch") == "branch")' <<<"$policies_json")"
  if [[ "$exists" == "true" ]]; then
    log_info "Deployment branch policy '${allowed_branch}' already present on '${env_name}'."
  else
    log_info "Adding deployment branch policy '${allowed_branch}' to '${env_name}'..."
    jq -n --arg b "$allowed_branch" '{ name: $b, type: "branch" }' \
      | gh api -X POST "repos/${owner}/${repo}/environments/${env_name}/deployment-branch-policies" --input - >/dev/null
  fi
  return 0
}

check_release_please_app_readiness() {
  local owner="$1"
  local repo="$2"
  local vars_json=""
  local has_app_var="false"

  if vars_json="$(gh api --paginate "repos/${owner}/${repo}/actions/variables" 2>/dev/null)"; then
    if jq -se 'map(.variables // []) | add // [] | any(.name == "RELEASE_PLEASE_APP_CLIENT_ID" or .name == "RELEASE_PLEASE_APP_ID")' <<<"$vars_json" >/dev/null 2>&1; then
      has_app_var="true"
    fi
  fi

  if [[ "$has_app_var" != "true" ]]; then
    log_warn "No repository-level RELEASE_PLEASE_APP_CLIENT_ID (or RELEASE_PLEASE_APP_ID) variable detected on ${owner}/${repo}."
    log_warn "Because can_approve_pull_request_reviews=false blocks GITHUB_TOKEN from creating PRs, release-please will fail with HTTP 403 unless:"
    log_warn "  1) (Recommended) You configure a scoped release-please GitHub App (Contents, Issues, and Pull requests: Read and write) via RELEASE_PLEASE_APP_CLIENT_ID + RELEASE_PLEASE_APP_PRIVATE_KEY at the repo or org level, OR"
    log_warn "  2) You re-run configure_github_security.sh with --allow-actions-pr-creation (if org policy permits; note GITHUB_TOKEN PRs do not auto-trigger required pull_request checks)."
  fi
}

main() {
  local target_dir="."
  local owner=""
  local repo=""
  local codeowner=""
  local require_signatures="false"
  local strict_no_bypass="false"
  local allow_actions_pr_creation="false"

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
      --codeowner)
        (( $# >= 2 )) || die "--codeowner requires an argument."
        codeowner="$2"
        shift 2
        ;;
      --require-signatures)
        require_signatures="true"
        shift
        ;;
      --no-require-signatures)
        require_signatures="false"
        shift
        ;;
      --strict-no-bypass)
        strict_no_bypass="true"
        shift
        ;;
      --allow-actions-pr-creation)
        allow_actions_pr_creation="true"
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

  require_cmd gh "Install GitHub CLI and authenticate with 'gh auth login'."
  require_cmd jq

  # Resolve owner/repo from git origin when omitted.
  if [[ -z "$owner" || -z "$repo" ]]; then
    if [[ -d "$target_dir" ]] && command -v git >/dev/null 2>&1; then
      local origin_url
      origin_url="$(git -C "$target_dir" remote get-url origin 2>/dev/null || true)"
      if [[ -n "$origin_url" ]]; then
        local parsed_owner="" parsed_repo=""
        if read -r parsed_owner parsed_repo < <(parse_any_github_owner_repo "$origin_url" || true); then
          [[ -z "$owner" ]] && owner="$parsed_owner"
          [[ -z "$repo" ]] && repo="$parsed_repo"
        fi
      fi
    fi
  fi

  if [[ -z "$owner" || -z "$repo" ]]; then
    die "Unable to resolve GitHub owner/repo. Pass --owner <OWNER> --repo <REPO> or run inside a Git repo with a GitHub origin."
  fi
  owner="${owner#@}"
  validate_github_handle "$owner" "GitHub owner"
  validate_github_handle "$repo" "GitHub repository"

  if [[ -n "$codeowner" ]]; then
    codeowner="${codeowner#@}"
    validate_github_handle "$codeowner" "codeowner"
  else
    codeowner="$(resolve_active_user)"
  fi

  local reviewer_id
  reviewer_id="$(resolve_active_user_id "$codeowner")"

  if [[ "$require_signatures" == "true" && -d "$target_dir" ]] && command -v git >/dev/null 2>&1; then
    check_git_signing_config "$target_dir" || true
  fi

  # 0. Inspect repository metadata and visibility.
  log_info "Inspecting repository ${owner}/${repo}..."
  local repo_json is_private
  repo_json="$(gh api "repos/${owner}/${repo}")"
  is_private="$(jq -r '.private' <<<"$repo_json")"
  if [[ "$is_private" != "true" && "$is_private" != "false" ]]; then
    die "Unexpected '.private' value from GitHub API for ${owner}/${repo}: ${is_private}"
  fi
  log_info "Repository visibility: $([[ "$is_private" == "true" ]] && printf 'private' || printf 'public')"

  # 1-3. Actions permissions (general + workflow + public/private fork PR policy).
  apply_repo_actions_permissions "$owner" "$repo" "$is_private" "$allow_actions_pr_creation"
  if [[ "$allow_actions_pr_creation" != "true" ]]; then
    check_release_please_app_readiness "$owner" "$repo"
  fi

  # 4. Idempotent Repository Rulesets.
  local plan_warnings=0
  local rulesets_err rulesets_json=""
  rulesets_err="$(mktemp)"
  if ! rulesets_json="$(gh api "repos/${owner}/${repo}/rulesets" 2>"$rulesets_err")"; then
    local rs_msg
    rs_msg="$(cat "$rulesets_err")"
    rm -f "$rulesets_err"
    if [[ "$is_private" == "true" ]] && grep -qiE '403|Upgrade to GitHub Pro|plan|public to enable' <<<"$rs_msg"; then
      log_warn "Repository Rulesets unavailable on private repository ${owner}/${repo} under current GitHub plan (requires Pro/Team/Enterprise or public repo)."
      plan_warnings=$((plan_warnings + 1))
    else
      die "Failed to list repository rulesets on ${owner}/${repo}: ${rs_msg}"
    fi
  else
    rm -f "$rulesets_err"
    local bypass_json
    bypass_json="$(build_bypass_actors_json "$strict_no_bypass")"

    local main_payload devel_payload tags_payload rc=0
    main_payload="$(build_protect_main_payload "$require_signatures" "$bypass_json")"
    devel_payload="$(build_protect_devel_payload "$require_signatures" "$bypass_json")"
    tags_payload="$(build_protect_tags_payload "$bypass_json")"

    upsert_ruleset "$owner" "$repo" "$is_private" "protect-main" "$main_payload" "$rulesets_json" || rc=$?
    if (( rc == 2 )); then
      plan_warnings=$((plan_warnings + 1))
    elif (( rc != 0 )); then
      exit "$rc"
    else
      rc=0
      upsert_ruleset "$owner" "$repo" "$is_private" "protect-devel" "$devel_payload" "$rulesets_json" || rc=$?
      if (( rc == 2 )); then plan_warnings=$((plan_warnings + 1)); elif (( rc != 0 )); then exit "$rc"; fi

      rc=0
      upsert_ruleset "$owner" "$repo" "$is_private" "protect-release-tags" "$tags_payload" "$rulesets_json" || rc=$?
      if (( rc == 2 )); then plan_warnings=$((plan_warnings + 1)); elif (( rc != 0 )); then exit "$rc"; fi
    fi
  fi

  # 5. Protected GitHub Environments.
  local env_rc=0
  configure_environment "$owner" "$repo" "$is_private" "beta-release" "devel" "$reviewer_id" || env_rc=$?
  if (( env_rc == 2 )); then plan_warnings=$((plan_warnings + 1)); elif (( env_rc != 0 )); then exit "$env_rc"; fi

  env_rc=0
  configure_environment "$owner" "$repo" "$is_private" "production-release" "main" "$reviewer_id" || env_rc=$?
  if (( env_rc == 2 )); then plan_warnings=$((plan_warnings + 1)); elif (( env_rc != 0 )); then exit "$env_rc"; fi

  if (( plan_warnings > 0 )); then
    log_warn "Security configuration completed on ${owner}/${repo} with ${plan_warnings} GitHub plan-gate warning(s)."
  else
    log_info "Security configuration applied cleanly to ${owner}/${repo} (reviewer: @${codeowner}, id=${reviewer_id})."
  fi
}

main "$@"
