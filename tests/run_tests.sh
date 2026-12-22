#!/usr/bin/env bash
# Comprehensive offline verification suite for the /github-dot-github skill.
# Executes zero live GitHub mutations: sandbox integration tests use isolated
# mktemp directories, a local bare Git remote, and a mocked `gh` CLI shim.
#
# Zero hardcoded usernames or organization names anywhere in this suite.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

SANDBOX_DIR=""
cleanup() {
  if [[ -n "$SANDBOX_DIR" && -d "$SANDBOX_DIR" ]]; then
    rm -rf "$SANDBOX_DIR"
  fi
}
trap cleanup EXIT

SANDBOX_DIR="$(mktemp -d)"

# ---------------------------------------------------------------------------
# Test Assertion & Output Helpers
# ---------------------------------------------------------------------------
t_pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf '[PASS] %s\n' "$1"
}

t_fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf '[FAIL] %s\n' "$1" >&2
}

t_skip() {
  SKIP_COUNT=$((SKIP_COUNT + 1))
  printf '[SKIP] %s\n' "$1"
}

t_section() {
  printf '\n=== %s ===\n' "$1"
}

assert_file_exists() {
  local path="$1"
  local label="$2"
  if [[ -f "$path" ]]; then
    t_pass "$label"
  else
    t_fail "${label} (missing: ${path})"
  fi
}

assert_zero_placeholders() {
  local dir="$1"
  local label="$2"
  local hits
  hits="$(grep -rnE '\{\{[A-Za-z0-9_]+\}\}' "$dir" --exclude-dir=.git 2>/dev/null || true)"
  if [[ -z "$hits" ]]; then
    t_pass "$label"
  else
    t_fail "${label} (found unrendered placeholders: $(printf '%s' "$hits" | head -n 3 | tr '\n' '; '))"
  fi
}

# ---------------------------------------------------------------------------
# Isolated Git Environment & Mocked `gh` Shim for Sandbox Tests
# ---------------------------------------------------------------------------
SANDBOX_GITCONFIG="${SANDBOX_DIR}/gitconfig"
cat > "$SANDBOX_GITCONFIG" <<'EOF'
[user]
	name = Example Maintainer
	email = example-user@example.invalid
[init]
	defaultBranch = main
[commit]
	gpgsign = false
[tag]
	gpgSign = false
[advice]
	defaultBranchName = false
EOF

# Run a command with isolated Git config and optional mocked gh prepended to PATH
run_sandboxed() {
  local mock_bin="$1"
  shift
  local new_path="${PATH}"
  if [[ -n "$mock_bin" ]]; then
    new_path="${mock_bin}:${PATH}"
  fi
  env \
    PATH="$new_path" \
    GIT_CONFIG_GLOBAL="$SANDBOX_GITCONFIG" \
    GIT_CONFIG_NOSYSTEM=1 \
    GIT_TERMINAL_PROMPT=0 \
    GH_PROMPT_DISABLED=1 \
    "$@"
}

# Create a configurable mocked `gh` binary in $1 backed by JSON fixtures in $2
create_mock_gh() {
  local bin_dir="$1"
  local state_dir="$2"
  mkdir -p "$bin_dir" "${state_dir}/api"

  cat > "${bin_dir}/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
STATE_DIR="${state_dir}"
printf '%s\n' "\$*" >> "\${STATE_DIR}/gh.log"

subcmd="\${1:-}"
shift || true

case "\$subcmd" in
  auth)
    case "\${1:-}" in
      status)
        echo "Logged in to github.com account example-user (mock)"
        exit 0
        ;;
    esac
    exit 0
    ;;
  org)
    case "\${1:-}" in
      list)
        echo "example-org"
        exit 0
        ;;
    esac
    exit 0
    ;;
  repo)
    case "\${1:-}" in
      create|edit)
        exit 0
        ;;
      view)
        if [[ -f "\${STATE_DIR}/repo_exists" ]]; then
          echo '{"name":"demo-app","owner":{"login":"example-org"}}'
          exit 0
        fi
        exit 1
        ;;
    esac
    exit 0
    ;;
  api)
    method="GET"
    jq_expr=""
    endpoint=""
    has_stdin_input=0
    while [[ \$# -gt 0 ]]; do
      case "\$1" in
        -X|--method)
          method="\$2"; shift 2 ;;
        --jq|-q)
          jq_expr="\$2"; shift 2 ;;
        --input)
          if [[ "\${2:-}" == "-" ]]; then
            has_stdin_input=1
          fi
          shift 2 ;;
        -H|--header|-f|--raw-field|-F|--field)
          shift 2 ;;
        --silent|--paginate|-i|--include)
          shift ;;
        -*)
          shift ;;
        *)
          if [[ -z "\$endpoint" ]]; then
            endpoint="\$1"
          fi
          shift ;;
      esac
    done
    endpoint="\${endpoint#/}"

    emit_json() {
      local payload="\$1"
      if [[ -n "\$jq_expr" ]]; then
        printf '%s' "\$payload" | jq -r "\$jq_expr"
      else
        printf '%s\n' "\$payload"
      fi
    }

    if [[ "\$method" != "GET" ]]; then
      req_body=""
      if [[ "\$has_stdin_input" -eq 1 ]]; then
        req_body="\$(cat | tr '\n' ' ' || true)"
      fi
      printf '%s %s %s\n' "\$method" "\$endpoint" "\$req_body" >> "\${STATE_DIR}/api_writes.log"
      emit_json '{"id":1}'
      exit 0
    fi

    case "\$endpoint" in
      user)
        emit_json '{"login":"example-user","id":100001}'
        ;;
      users/*)
        uname="\${endpoint#users/}"
        emit_json "{\"login\":\"\${uname}\",\"id\":100001}"
        ;;
      repos/example-org/demo-app)
        emit_json "\$(cat "\${STATE_DIR}/api/repo.json")"
        ;;
      repos/example-org/demo-app/branches/main)
        emit_json '{"name":"main"}'
        ;;
      repos/example-org/demo-app/branches/devel)
        emit_json '{"name":"devel"}'
        ;;
      repos/example-org/demo-app/rulesets)
        emit_json "\$(cat "\${STATE_DIR}/api/rulesets.json")"
        ;;
      repos/example-org/demo-app/rulesets/*)
        rs_id="\${endpoint##*/}"
        if [[ -f "\${STATE_DIR}/api/ruleset_\${rs_id}.json" ]]; then
          emit_json "\$(cat "\${STATE_DIR}/api/ruleset_\${rs_id}.json")"
        else
          echo "Not Found" >&2
          exit 1
        fi
        ;;
      repos/example-org/demo-app/actions/permissions)
        emit_json "\$(cat "\${STATE_DIR}/api/actions_permissions.json")"
        ;;
      repos/example-org/demo-app/actions/permissions/workflow)
        emit_json "\$(cat "\${STATE_DIR}/api/actions_workflow_permissions.json")"
        ;;
      repos/example-org/demo-app/actions/variables)
        if [[ -f "\${STATE_DIR}/api/actions_variables.json" ]]; then
          emit_json "\$(cat "\${STATE_DIR}/api/actions_variables.json")"
        else
          echo "Not Found" >&2
          exit 1
        fi
        ;;
      repos/example-org/demo-app/actions/permissions/fork-pr-contributor-approval)
        emit_json "\$(cat "\${STATE_DIR}/api/fork_pr_public.json")"
        ;;
      repos/example-org/demo-app/actions/permissions/fork-pr-workflows-private-repos)
        emit_json "\$(cat "\${STATE_DIR}/api/fork_pr_private.json")"
        ;;
      repos/example-org/demo-app/environments/beta-release)
        emit_json "\$(cat "\${STATE_DIR}/api/env_beta.json")"
        ;;
      repos/example-org/demo-app/environments/beta-release/deployment-branch-policies)
        emit_json "\$(cat "\${STATE_DIR}/api/env_beta_policies.json")"
        ;;
      repos/example-org/demo-app/environments/production-release)
        emit_json "\$(cat "\${STATE_DIR}/api/env_prod.json")"
        ;;
      repos/example-org/demo-app/environments/production-release/deployment-branch-policies)
        emit_json "\$(cat "\${STATE_DIR}/api/env_prod_policies.json")"
        ;;
      *)
        echo "Mock gh: unhandled endpoint GET \${endpoint}" >&2
        exit 1
        ;;
    esac
    ;;
  *)
    exit 0
    ;;
esac
EOF
  chmod +x "${bin_dir}/gh"
}

write_compliant_mock_fixtures() {
  local api_dir="$1"
  mkdir -p "$api_dir"

  cat > "${api_dir}/repo.json" <<'EOF'
{"name":"demo-app","default_branch":"devel","private":false}
EOF

  # List endpoint returns summary objects (real GitHub API shape) to verify detail hydration!
  cat > "${api_dir}/rulesets.json" <<'EOF'
[
  {"id":101,"name":"protect-main","target":"branch","enforcement":"active"},
  {"id":102,"name":"protect-devel","target":"branch","enforcement":"active"},
  {"id":103,"name":"protect-release-tags","target":"tag","enforcement":"active"}
]
EOF

  cat > "${api_dir}/ruleset_101.json" <<'EOF'
{
  "id": 101,
  "name": "protect-main",
  "target": "branch",
  "enforcement": "active",
  "conditions": {"ref_name": {"include": ["refs/heads/main"], "exclude": []}},
  "bypass_actors": [],
  "rules": [
    {"type": "deletion"},
    {"type": "non_fast_forward"},
    {
      "type": "pull_request",
      "parameters": {
        "required_approving_review_count": 1,
        "dismiss_stale_reviews_on_push": true,
        "require_code_owner_review": true,
        "require_last_push_approval": false,
        "required_review_thread_resolution": true,
        "allowed_merge_methods": ["merge", "squash"]
      }
    },
    {
      "type": "required_status_checks",
      "parameters": {
        "strict_required_status_checks_policy": true,
        "do_not_enforce_on_create": false,
        "required_status_checks": [
          {"context": "enforce-main-source-branch", "integration_id": 15368},
          {"context": "workflow-security-audit", "integration_id": 15368}
        ]
      }
    }
  ]
}
EOF

  cat > "${api_dir}/ruleset_102.json" <<'EOF'
{
  "id": 102,
  "name": "protect-devel",
  "target": "branch",
  "enforcement": "active",
  "conditions": {"ref_name": {"include": ["refs/heads/devel"], "exclude": []}},
  "bypass_actors": [],
  "rules": [
    {"type": "deletion"},
    {"type": "non_fast_forward"},
    {
      "type": "pull_request",
      "parameters": {
        "required_approving_review_count": 1,
        "dismiss_stale_reviews_on_push": true,
        "require_code_owner_review": true,
        "require_last_push_approval": false,
        "required_review_thread_resolution": true
      }
    },
    {
      "type": "required_status_checks",
      "parameters": {
        "strict_required_status_checks_policy": true,
        "required_status_checks": [
          {"context": "workflow-security-audit", "integration_id": 15368}
        ]
      }
    }
  ]
}
EOF

  cat > "${api_dir}/ruleset_103.json" <<'EOF'
{
  "id": 103,
  "name": "protect-release-tags",
  "target": "tag",
  "enforcement": "active",
  "conditions": {"ref_name": {"include": ["refs/tags/v*"], "exclude": []}},
  "bypass_actors": [],
  "rules": [
    {"type": "deletion"},
    {"type": "update"}
  ]
}
EOF

  cat > "${api_dir}/actions_permissions.json" <<'EOF'
{"enabled":true,"allowed_actions":"all","sha_pinning_required":true}
EOF

  cat > "${api_dir}/actions_workflow_permissions.json" <<'EOF'
{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}
EOF

  cat > "${api_dir}/actions_variables.json" <<'EOF'
{"total_count":1,"variables":[{"name":"RELEASE_PLEASE_APP_CLIENT_ID","value":"Iv23liExampleClientId"}]}
EOF

  cat > "${api_dir}/fork_pr_public.json" <<'EOF'
{"approval_policy":"all_external_contributors"}
EOF

  cat > "${api_dir}/fork_pr_private.json" <<'EOF'
{
  "run_workflows_from_fork_pull_requests": false,
  "send_write_tokens_to_workflows": false,
  "send_secrets_and_variables": false,
  "require_approval_for_fork_pr_workflows": true
}
EOF

  cat > "${api_dir}/env_beta.json" <<'EOF'
{
  "name": "beta-release",
  "protection_rules": [
    {"id": 1, "type": "required_reviewers", "reviewers": [{"type": "User", "reviewer": {"id": 100001, "login": "example-user"}}]}
  ],
  "deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}
}
EOF

  cat > "${api_dir}/env_beta_policies.json" <<'EOF'
{"total_count": 1, "branch_policies": [{"id": 11, "name": "devel", "type": "branch"}]}
EOF

  cat > "${api_dir}/env_prod.json" <<'EOF'
{
  "name": "production-release",
  "protection_rules": [
    {"id": 2, "type": "required_reviewers", "reviewers": [{"type": "User", "reviewer": {"id": 100001, "login": "example-user"}}]}
  ],
  "deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}
}
EOF

  cat > "${api_dir}/env_prod_policies.json" <<'EOF'
{"total_count": 1, "branch_policies": [{"id": 12, "name": "main", "type": "branch"}]}
EOF
}

# ---------------------------------------------------------------------------
# SUITE 1: shellcheck -S warning on ALL scripts
# ---------------------------------------------------------------------------
test_suite_1_shellcheck() {
  t_section "Suite 1: shellcheck -S warning on all shell scripts"
  if ! command -v shellcheck >/dev/null 2>&1; then
    t_fail "shellcheck is not installed in PATH"
    return
  fi

  local -a scripts=()
  local f
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    scripts+=("$f")
  done < <(
    find "${SKILL_ROOT}/scripts" "${SKILL_ROOT}/tests" -type f -name '*.sh' | sort
  )

  if [[ "${#scripts[@]}" -lt 9 ]]; then
    t_fail "Expected at least 9 shell scripts under scripts/ and tests/, found ${#scripts[@]}"
    return
  fi

  local sc_out=""
  if sc_out="$(cd "$SKILL_ROOT" && shellcheck -S warning "${scripts[@]}" 2>&1)"; then
    t_pass "shellcheck -S warning passed with zero warnings across ${#scripts[@]} script(s)"
  else
    t_fail "shellcheck -S warning reported issues:"
    printf '%s\n' "$sc_out" >&2
  fi

  # Verify executable bits on scripts/*.sh and tests/run_tests.sh
  local non_exec=()
  for f in "${SKILL_ROOT}/scripts"/*.sh "${SKILL_ROOT}/tests/run_tests.sh"; do
    [[ -f "$f" ]] || continue
    if [[ ! -x "$f" ]]; then
      non_exec+=("${f#"${SKILL_ROOT}/"}")
    fi
  done
  if [[ "${#non_exec[@]}" -eq 0 ]]; then
    t_pass "All top-level scripts and tests/run_tests.sh are executable (+x)"
  else
    t_fail "Non-executable script(s): ${non_exec[*]}"
  fi
}

# ---------------------------------------------------------------------------
# SUITE 2: jq . validation on ALL JSON files under templates/
# ---------------------------------------------------------------------------
test_suite_2_json() {
  t_section "Suite 2: jq validation on all JSON files under templates/"
  local -a json_files=()
  local f
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    json_files+=("$f")
  done < <(find "${SKILL_ROOT}/templates" -type f -name '*.json' | sort)

  if [[ "${#json_files[@]}" -lt 5 ]]; then
    t_fail "Expected at least 5 JSON files under templates/, found ${#json_files[@]}"
    return
  fi

  local bad=0
  for f in "${json_files[@]}"; do
    if ! jq empty "$f" >/dev/null 2>&1; then
      t_fail "Invalid JSON: ${f#"${SKILL_ROOT}/"}"
      bad=$((bad + 1))
    fi
  done
  if [[ "$bad" -eq 0 ]]; then
    t_pass "All ${#json_files[@]} JSON template file(s) validated cleanly with jq"
  fi
}

# ---------------------------------------------------------------------------
# SUITE 3: YAML syntax validation on ALL .yml/.yaml files under templates/
# ---------------------------------------------------------------------------
test_suite_3_yaml() {
  t_section "Suite 3: YAML syntax validation on all .yml/.yaml files under templates/"
  local -a yaml_files=()
  local f
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    yaml_files+=("$f")
  done < <(
    find "${SKILL_ROOT}/templates" -type f \
      \( -name '*.yml' -o -name '*.yaml' -o -name '*.yml.tmpl' -o -name '*.yaml.tmpl' \) | sort
  )

  if [[ "${#yaml_files[@]}" -lt 5 ]]; then
    t_fail "Expected at least 5 YAML files under templates/, found ${#yaml_files[@]}"
    return
  fi

  if command -v python3 >/dev/null 2>&1 && python3 -c "import yaml" >/dev/null 2>&1; then
    local py_err=""
    if py_err="$(python3 - "${yaml_files[@]}" <<'PYEOF' 2>&1
import re, sys, yaml

subs = {
    "{{OWNER}}": "example-org",
    "{{ORG}}": "example-org",
    "{{REPO}}": "demo-app",
    "{{CODEOWNER}}": "example-user",
    "{{RELEASE_TYPE}}": "simple",
    "{{INITIAL_VERSION}}": "0.1.0",
    "{{INITIAL_BETA_VERSION}}": "0.1.0-beta.1",
    "{{DEFAULT_BRANCH}}": "devel",
}

errors = []
for path in sys.argv[1:]:
    with open(path, "r", encoding="utf-8") as fh:
        content = fh.read()
    if path.endswith(".tmpl"):
        for k, v in subs.items():
            content = content.replace(k, v)
    else:
        leftover = re.findall(r"\{\{[A-Za-z0-9_]+\}\}", content)
        if leftover:
            errors.append(f"{path}: unrendered placeholder(s) in non-.tmpl YAML: {leftover}")
    try:
        doc = yaml.safe_load(content)
        if doc is None:
            errors.append(f"{path}: parsed as empty YAML document")
    except Exception as exc:
        errors.append(f"{path}: {exc}")

if errors:
    print("\n".join(errors))
    sys.exit(1)
PYEOF
    )"; then
      t_pass "Python yaml.safe_load validated all ${#yaml_files[@]} YAML template file(s)"
    else
      t_fail "YAML syntax validation failed:"
      printf '%s\n' "$py_err" >&2
    fi
  else
    # Fallback structural check when PyYAML is not installed
    local bad=0
    for f in "${yaml_files[@]}"; do
      if grep -Pq '\t' "$f" 2>/dev/null || [[ ! -s "$f" ]]; then
        t_fail "Fallback YAML check failed (tab indentation or empty): ${f#"${SKILL_ROOT}/"}"
        bad=$((bad + 1))
      fi
    done
    if [[ "$bad" -eq 0 ]]; then
      t_pass "Fallback YAML structural check passed across ${#yaml_files[@]} file(s)"
    fi
  fi
}

# ---------------------------------------------------------------------------
# SUITE 4: Strict Zero-Hardcoding Test
# ---------------------------------------------------------------------------
test_suite_4_zero_hardcoding() {
  t_section "Suite 4: Strict zero-hardcoding audit"

  local -a scan_targets=()
  local item
  for item in SKILL.md README.md LICENSE references scripts templates tests; do
    if [[ -e "${SKILL_ROOT}/${item}" ]]; then
      scan_targets+=("${SKILL_ROOT}/${item}")
    fi
  done

  # Verify CODEOWNERS.tmpl uses placeholder rather than a literal handle
  local co_tmpl="${SKILL_ROOT}/templates/repo/.github/CODEOWNERS.tmpl"
  if [[ -f "$co_tmpl" ]] && grep -Eq '^\*[[:space:]]+@\{\{CODEOWNER\}\}' "$co_tmpl"; then
    t_pass "CODEOWNERS.tmpl uses dynamic @{{CODEOWNER}} placeholder"
  else
    t_fail "CODEOWNERS.tmpl does not enforce '* @{{CODEOWNER}}'"
  fi

  # Dynamically collect active GitHub user and organizations if gh is authenticated
  local -a forbidden_idents=()
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    local active_login="" org_line=""
    active_login="$(gh api user --jq '.login' 2>/dev/null | tr -d '\r\n' || true)"
    if [[ -n "$active_login" ]]; then
      forbidden_idents+=("$active_login")
    fi
    while IFS= read -r org_line; do
      org_line="$(printf '%s' "$org_line" | tr -d '\r\n')"
      [[ -n "$org_line" ]] || continue
      forbidden_idents+=("$org_line")
    done < <(gh org list 2>/dev/null || true)
  fi

  if [[ "${#forbidden_idents[@]}" -eq 0 ]]; then
    t_skip "gh CLI not authenticated or no live user/org identities available; skipped dynamic identity grep"
    return
  fi

  local ident hits="" found_leak=0
  for ident in "${forbidden_idents[@]}"; do
    hits="$(grep -rnFi -- "$ident" "${scan_targets[@]}" 2>/dev/null || true)"
    if [[ -n "$hits" ]]; then
      t_fail "Hardcoded active GitHub identity detected in skill files (${#hits} byte(s) matched)"
      printf '%s\n' "$hits" | head -n 5 >&2
      found_leak=1
    fi
  done
  if [[ "$found_leak" -eq 0 ]]; then
    t_pass "Zero occurrences of active gh user or organization name(s) across all skill files (${#forbidden_idents[@]} identity check(s))"
  fi
}

# ---------------------------------------------------------------------------
# SUITE 5: 100% SHA-Pinning Test on ALL Workflow Templates
# ---------------------------------------------------------------------------
test_suite_5_sha_pinning_templates() {
  t_section "Suite 5: 100% SHA-pinning verification on all workflow templates"

  local stage_dir="${SANDBOX_DIR}/sha-template-stage"
  mkdir -p "${stage_dir}/.github/workflows"

  local -a wf_sources=()
  local f
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    wf_sources+=("$f")
  done < <(
    find \
      "${SKILL_ROOT}/templates/repo/.github/workflows" \
      "${SKILL_ROOT}/templates/org/dot-github/workflow-templates" \
      -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' -o -name '*.yml.tmpl' \) 2>/dev/null | sort
  )

  if [[ "${#wf_sources[@]}" -lt 5 ]]; then
    t_fail "Expected at least 5 workflow templates, found ${#wf_sources[@]}"
    return
  fi

  local -a rel_staged=()
  local idx=0 base dest
  for f in "${wf_sources[@]}"; do
    idx=$((idx + 1))
    base="$(basename "$f")"
    base="${base%.tmpl}"
    dest="${stage_dir}/.github/workflows/${idx}-${base}"
    sed \
      -e 's/{{OWNER}}/example-org/g' \
      -e 's/{{ORG}}/example-org/g' \
      -e 's/{{REPO}}/demo-app/g' \
      -e 's/{{CODEOWNER}}/example-user/g' \
      -e 's/\$default-branch/devel/g' \
      "$f" > "$dest"
    rel_staged+=(".github/workflows/${idx}-${base}")
  done

  if command -v ratchet >/dev/null 2>&1; then
    local r_out="" r_rc=0
    r_out="$(cd "$stage_dir" && ratchet lint "${rel_staged[@]}" </dev/null 2>&1)" || r_rc=$?
    r_out="$(printf '%s\n' "$r_out" | tr -d '\r' | grep -Ev '^WARN\[[0-9]+\] The input device is not a TTY' || true)"
    if [[ "$r_rc" -eq 0 ]]; then
      t_pass "ratchet lint passed on all ${#rel_staged[@]} workflow template(s)"
    else
      t_fail "ratchet lint failed on workflow templates: ${r_out}"
    fi
  else
    t_skip "ratchet not installed; relying on regex defense-in-depth"
  fi

  # Strict regex audit across all staged workflow templates
  local bad_pins=""
  local sf
  for sf in "${stage_dir}/.github/workflows"/*.yml; do
    [[ -f "$sf" ]] || continue
    local res
    res="$(awk -v fname="$(basename "$sf")" '
      function ltrim_len(s) { match(s, /^[[:space:]]*/); return RLENGTH }
      BEGIN { in_run = 0; run_ind = -1 }
      {
        sub(/\r$/, ""); ind = ltrim_len($0)
        if (in_run) {
          if ($0 !~ /^[[:space:]]*$/ && ind <= run_ind) { in_run = 0; run_ind = -1 }
          else next
        }
        if ($0 ~ /^[[:space:]]*$/ || $0 ~ /^[[:space:]]*#/) next
        if ($0 ~ /^[[:space:]]*(-[[:space:]]+)?(run|script):[[:space:]]*[|>][+-]?[0-9]*[+-]?([[:space:]]*#.*)?$/) {
          in_run = 1
          if (match($0, /^[[:space:]]*-[[:space:]]+/)) run_ind = RLENGTH
          else run_ind = ind
          next
        }
        if ($0 ~ /^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*/) {
          rest = $0; sub(/^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*/, "", rest)
          comment = ""; ref = rest
          if (match(rest, /[[:space:]]+#.*$/)) {
            comment = substr(rest, RSTART); ref = substr(rest, 1, RSTART - 1)
          }
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", ref); gsub(/^["'\'']|["'\'']$/, "", ref)
          if (ref ~ /^\.\//) next
          if (ref ~ /^docker:\/\// && ref ~ /@sha256:[0-9a-f]{64}$/) next
          if (ref ~ /@[0-9a-f]{40}$/) next
          if (comment ~ /#[[:space:]]*ratchet:exclude([[:space:]]|$)/ &&
              ref ~ /^slsa-framework\/(actions|slsa-github-generator)\/\.github\/workflows\/[^@]+@v[0-9]+\.[0-9]+\.[0-9]+$/) next
          printf "%s:%d: %s\n", fname, NR, ref
        }
      }
    ' "$sf")"
    if [[ -n "$res" ]]; then
      bad_pins="${bad_pins:+${bad_pins}; }${res}"
    fi
  done

  if [[ -z "$bad_pins" ]]; then
    t_pass "Regex audit confirmed 100% 40-char SHA pinning (or valid SLSA semver exception) across all workflow templates"
  else
    t_fail "Unpinned workflow template reference(s): ${bad_pins}"
  fi
}

# ---------------------------------------------------------------------------
# SUITE 6: Sandbox Integration, Negative & Mocked Online API Tests
# ---------------------------------------------------------------------------
test_suite_6_sandbox() {
  t_section "Suite 6: Sandbox integration, negative fail-closed & mocked online API tests"

  local mock_bin="${SANDBOX_DIR}/mock-bin"
  local mock_state="${SANDBOX_DIR}/mock-state"
  create_mock_gh "$mock_bin" "$mock_state"
  write_compliant_mock_fixtures "${mock_state}/api"

  # -------------------------------------------------------------------------
  # 6a. init_repo.sh --skip-remote + verify_security.sh --offline
  # -------------------------------------------------------------------------
  local repo_init="${SANDBOX_DIR}/repo-init"
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/init_repo.sh" \
      --dir "$repo_init" \
      --skip-remote \
      --non-interactive \
      --owner example-org \
      --repo demo-app \
      --codeowner example-user >/dev/null 2>&1; then
    t_pass "6a. init_repo.sh --skip-remote succeeded cleanly"
  else
    t_fail "6a. init_repo.sh --skip-remote failed"
    return
  fi

  if git -C "$repo_init" show-ref --verify --quiet refs/heads/main && \
     git -C "$repo_init" show-ref --verify --quiet refs/heads/devel; then
    t_pass "6a. Both 'main' and 'devel' local branches created"
  else
    t_fail "6a. Missing 'main' or 'devel' branch after init_repo.sh"
  fi

  assert_zero_placeholders "$repo_init" "6a. Zero leftover {{...}} placeholders in rendered repo templates"
  assert_file_exists "${repo_init}/.github/CODEOWNERS" "6a. .github/CODEOWNERS rendered"
  assert_file_exists "${repo_init}/.github/SECURITY.md" "6a. .github/SECURITY.md rendered"
  assert_file_exists "${repo_init}/.github/workflows/enforce-main-source-branch.yml" "6a. enforce-main-source-branch.yml installed"
  assert_file_exists "${repo_init}/.github/workflows/release-beta.yml" "6a. release-beta.yml installed"
  assert_file_exists "${repo_init}/.github/workflows/release-production.yml" "6a. release-production.yml installed"
  assert_file_exists "${repo_init}/.github/workflows/security-audit.yml" "6a. security-audit.yml installed"
  assert_file_exists "${repo_init}/release-please-config-beta.json" "6a. release-please-config-beta.json installed"
  assert_file_exists "${repo_init}/release-please-config.json" "6a. release-please-config.json installed"
  assert_file_exists "${repo_init}/.release-please-manifest-beta.json" "6a. .release-please-manifest-beta.json installed"
  assert_file_exists "${repo_init}/.release-please-manifest.json" "6a. .release-please-manifest.json installed"

  # Set SSH origin and verify offline security audit returns EXIT 0 (both human & JSON)
  if git -C "$repo_init" remote get-url origin >/dev/null 2>&1; then
    git -C "$repo_init" remote set-url origin "git@github.com:example-org/demo-app.git"
  else
    git -C "$repo_init" remote add origin "git@github.com:example-org/demo-app.git"
  fi

  local vs_out=""
  if vs_out="$(run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_init" --offline --codeowner example-user 2>&1)"; then
    t_pass "6a. verify_security.sh --offline returned EXIT 0 on initialized repo"
  else
    t_fail "6a. verify_security.sh --offline failed unexpectedly:"
    printf '%s\n' "$vs_out" >&2
  fi

  local vs_json=""
  if vs_json="$(run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_init" --offline --codeowner example-user --json)" && \
     printf '%s' "$vs_json" | jq -e '.summary.status == "PASS" and .summary.fail == 0' >/dev/null 2>&1; then
    t_pass "6a. verify_security.sh --offline --json produced valid PASS JSON report"
  else
    t_fail "6a. verify_security.sh --offline --json failed or returned invalid JSON"
  fi

  # Prove verify_security.sh is 100% self-contained when run standalone outside the skill repo
  local standalone_auditor="${SANDBOX_DIR}/standalone_verify_security.sh"
  cp "${SKILL_ROOT}/scripts/verify_security.sh" "$standalone_auditor"
  chmod +x "$standalone_auditor"
  if run_sandboxed "$mock_bin" "$standalone_auditor" \
      --dir "$repo_init" --offline --codeowner example-user >/dev/null 2>&1; then
    t_pass "6a. verify_security.sh executes cleanly standalone outside the skill repo"
  else
    t_fail "6a. verify_security.sh failed when copied standalone outside the skill repo"
  fi

  # -------------------------------------------------------------------------
  # 6b. sync_upstream.sh + start_epic.sh "Add OAuth Login"
  # -------------------------------------------------------------------------
  local bare_remote="${SANDBOX_DIR}/remote.git"
  local repo_work="${SANDBOX_DIR}/repo-work"
  local repo_peer="${SANDBOX_DIR}/repo-peer"

  run_sandboxed "" git init --bare "$bare_remote" >/dev/null 2>&1
  cp -a "$repo_init" "$repo_work"
  git -C "$repo_work" remote set-url origin "$bare_remote"
  run_sandboxed "" git -C "$repo_work" push -u origin main devel >/dev/null 2>&1

  # Simulate upstream commit landing on origin/devel from a peer clone
  run_sandboxed "" git clone "$bare_remote" "$repo_peer" >/dev/null 2>&1
  run_sandboxed "" git -C "$repo_peer" checkout -B devel origin/devel >/dev/null 2>&1
  printf 'upstream feature\n' > "${repo_peer}/upstream.txt"
  run_sandboxed "" git -C "$repo_peer" add upstream.txt
  run_sandboxed "" git -C "$repo_peer" commit -m "feat: upstream change on devel" >/dev/null 2>&1
  run_sandboxed "" git -C "$repo_peer" push origin devel >/dev/null 2>&1
  local upstream_devel_sha
  upstream_devel_sha="$(git -C "$repo_peer" rev-parse HEAD)"

  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/sync_upstream.sh" --dir "$repo_work" >/dev/null 2>&1 && \
     [[ "$(git -C "$repo_work" rev-parse devel)" == "$upstream_devel_sha" ]]; then
    t_pass "6b. sync_upstream.sh cleanly synced main and fast-forwarded devel to origin/devel"
  else
    t_fail "6b. sync_upstream.sh failed to sync devel to origin/devel"
  fi

  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/start_epic.sh" "Add OAuth Login" --dir "$repo_work" >/dev/null 2>&1; then
    local cur_branch epic_sha devel_sha
    cur_branch="$(git -C "$repo_work" rev-parse --abbrev-ref HEAD)"
    epic_sha="$(git -C "$repo_work" rev-parse HEAD)"
    devel_sha="$(git -C "$repo_work" rev-parse devel)"
    if [[ "$cur_branch" == "epic/add-oauth-login" && "$epic_sha" == "$devel_sha" ]]; then
      t_pass "6b. start_epic.sh cut branch 'epic/add-oauth-login' cleanly from synced devel HEAD"
    else
      t_fail "6b. start_epic.sh produced branch='${cur_branch}' sha='${epic_sha}' (expected epic/add-oauth-login @ ${devel_sha})"
    fi
  else
    t_fail "6b. start_epic.sh failed"
  fi

  # -------------------------------------------------------------------------
  # 6c. sync_upstream.sh --post-release-sync
  # -------------------------------------------------------------------------
  run_sandboxed "" git -C "$repo_work" checkout devel >/dev/null 2>&1
  # Simulate production release commit on origin/main bumping manifest to 1.3.0
  run_sandboxed "" git -C "$repo_peer" checkout -B main origin/main >/dev/null 2>&1
  run_sandboxed "" git -C "$repo_peer" merge --no-ff -m "chore(main): promote devel to main" origin/devel >/dev/null 2>&1
  printf '{\n  ".": "1.3.0"\n}\n' > "${repo_peer}/.release-please-manifest.json"
  run_sandboxed "" git -C "$repo_peer" add .release-please-manifest.json
  run_sandboxed "" git -C "$repo_peer" commit -m "chore(main): release 1.3.0" >/dev/null 2>&1
  run_sandboxed "" git -C "$repo_peer" tag v1.3.0
  run_sandboxed "" git -C "$repo_peer" push origin main --tags >/dev/null 2>&1

  local devel_before_sync
  devel_before_sync="$(git -C "$repo_work" rev-parse devel)"

  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/sync_upstream.sh" --dir "$repo_work" --post-release-sync >/dev/null 2>&1; then
    local beta_ver_synced=""
    beta_ver_synced="$(jq -r '.["."] // empty' "${repo_work}/.release-please-manifest-beta.json")"
    local has_merge_commit=0
    if git -C "$repo_work" merge-base --is-ancestor "$devel_before_sync" HEAD && \
       git -C "$repo_work" merge-base --is-ancestor origin/main HEAD && \
       [[ -n "$(git -C "$repo_work" rev-list --merges "${devel_before_sync}..HEAD")" ]]; then
      has_merge_commit=1
    fi
    if [[ "$beta_ver_synced" == "1.3.0" && "$has_merge_commit" -eq 1 ]]; then
      t_pass "6c. sync_upstream.sh --post-release-sync created clean merge commit (zero force push) and synced .release-please-manifest-beta.json to 1.3.0"
    else
      t_fail "6c. post-release-sync check failed (beta_manifest='${beta_ver_synced}', has_merge_commit=${has_merge_commit})"
    fi
  else
    t_fail "6c. sync_upstream.sh --post-release-sync exited non-zero"
  fi

  # -------------------------------------------------------------------------
  # 6d. retrofit_repo.sh on existing legacy repo (main-only + HTTPS remote)
  # -------------------------------------------------------------------------
  local repo_legacy="${SANDBOX_DIR}/repo-legacy"
  mkdir -p "${repo_legacy}/.github"
  run_sandboxed "" git -C "$repo_legacy" init -b main >/dev/null 2>&1
  run_sandboxed "" git -C "$repo_legacy" remote add origin "https://github.com/example-org/legacy-app.git"
  printf '# Existing Custom Guide\nCUSTOM_SENTINEL_DO_NOT_CLOBBER\n' > "${repo_legacy}/.github/CONTRIBUTING.md"
  printf '# Legacy App\n' > "${repo_legacy}/README.md"
  run_sandboxed "" git -C "$repo_legacy" add -A
  run_sandboxed "" git -C "$repo_legacy" commit -m "chore: legacy initial commit" >/dev/null 2>&1

  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/retrofit_repo.sh" \
      --dir "$repo_legacy" --codeowner example-user --non-interactive >/dev/null 2>&1; then
    local legacy_origin=""
    legacy_origin="$(git -C "$repo_legacy" remote get-url origin)"
    if [[ "$legacy_origin" == "git@github.com:example-org/legacy-app.git" ]]; then
      t_pass "6d. retrofit_repo.sh converted HTTPS origin to SSH (${legacy_origin})"
    else
      t_fail "6d. retrofit_repo.sh failed to convert HTTPS origin (got: '${legacy_origin}')"
    fi

    if git -C "$repo_legacy" show-ref --verify --quiet refs/heads/main && \
       git -C "$repo_legacy" show-ref --verify --quiet refs/heads/devel; then
      t_pass "6d. retrofit_repo.sh ensured both 'main' and 'devel' branches exist"
    else
      t_fail "6d. retrofit_repo.sh did not create 'devel' alongside 'main'"
    fi

    if grep -Fq "CUSTOM_SENTINEL_DO_NOT_CLOBBER" "${repo_legacy}/.github/CONTRIBUTING.md"; then
      t_pass "6d. retrofit_repo.sh preserved existing custom .github/CONTRIBUTING.md without clobbering"
    else
      t_fail "6d. retrofit_repo.sh clobbered existing custom .github/CONTRIBUTING.md"
    fi

    if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
        --dir "$repo_legacy" --offline --codeowner example-user >/dev/null 2>&1; then
      t_pass "6d. retrofitted legacy repo passes verify_security.sh --offline"
    else
      t_fail "6d. retrofitted legacy repo failed verify_security.sh --offline"
    fi
  else
    t_fail "6d. retrofit_repo.sh exited non-zero"
  fi

  # -------------------------------------------------------------------------
  # 6e. init_org_dot_github.sh (--mode public, --mode private, fail-closed mismatch)
  # -------------------------------------------------------------------------
  local org_pub="${SANDBOX_DIR}/org-public"
  local org_priv="${SANDBOX_DIR}/org-private"
  local org_bad="${SANDBOX_DIR}/org-bad"

  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/init_org_dot_github.sh" \
      --dir "$org_pub" --owner example-org --mode public --codeowner example-user \
      --skip-remote --non-interactive >/dev/null 2>&1; then
    assert_file_exists "${org_pub}/profile/README.md" "6e. public .github profile/README.md created"
    assert_file_exists "${org_pub}/workflow-templates/hardened-ci.yml" "6e. public .github workflow-templates/hardened-ci.yml created"
    assert_file_exists "${org_pub}/workflow-templates/hardened-ci.properties.json" "6e. public .github workflow-templates/hardened-ci.properties.json created"
    if [[ -n "$(find "${org_pub}/agents" -maxdepth 1 -type f -name '*.md' 2>/dev/null)" ]]; then
      t_pass "6e. public .github agents/*.md created"
    else
      t_fail "6e. public .github missing agents/*.md"
    fi
    assert_zero_placeholders "$org_pub" "6e. public .github has zero leftover {{...}} placeholders"
  else
    t_fail "6e. init_org_dot_github.sh --mode public failed"
  fi

  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/init_org_dot_github.sh" \
      --dir "$org_priv" --owner example-org --mode private --codeowner example-user \
      --skip-remote --non-interactive >/dev/null 2>&1; then
    assert_file_exists "${org_priv}/profile/README.md" "6e. .github-private profile/README.md created"
    if [[ -n "$(find "${org_priv}/agents" -maxdepth 1 -type f -name '*.md' 2>/dev/null)" ]]; then
      t_pass "6e. .github-private agents/*.md created"
    else
      t_fail "6e. .github-private missing agents/*.md"
    fi
    assert_zero_placeholders "$org_priv" "6e. .github-private has zero leftover {{...}} placeholders"
  else
    t_fail "6e. init_org_dot_github.sh --mode private failed"
  fi

  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/init_org_dot_github.sh" \
      --dir "$org_bad" --owner example-org --mode private --visibility public \
      --codeowner example-user --skip-remote --non-interactive >/dev/null 2>&1; then
    t_fail "6e. init_org_dot_github.sh --mode private --visibility public should fail closed but exited 0"
  else
    t_pass "6e. init_org_dot_github.sh --mode private --visibility public failed closed (non-zero)"
  fi

  # -------------------------------------------------------------------------
  # 6f. Fail-Closed Negative Tests for verify_security.sh --offline (a through h + extras)
  # -------------------------------------------------------------------------
  run_neg_case() {
    local case_name="$1"
    local mut_dir="$2"
    if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
        --dir "$mut_dir" --offline --codeowner example-user >/dev/null 2>&1; then
      t_fail "6f(${case_name}). verify_security.sh should FAIL closed but exited 0"
    else
      t_pass "6f(${case_name}). verify_security.sh failed closed (non-zero)"
    fi
  }

  # (a) HTTPS origin instead of SSH
  local neg_a="${SANDBOX_DIR}/neg-a"
  cp -a "$repo_init" "$neg_a"
  git -C "$neg_a" remote set-url origin "https://github.com/example-org/demo-app.git"
  run_neg_case "a-https-origin" "$neg_a"

  # (b) Mutable @v4 action ref instead of 40-char SHA
  local neg_b="${SANDBOX_DIR}/neg-b"
  cp -a "$repo_init" "$neg_b"
  cat > "${neg_b}/.github/workflows/mutable-action.yml" <<'EOF'
name: Mutable Action
on: push
permissions: {}
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          persist-credentials: false
EOF
  run_neg_case "b-mutable-action-v4" "$neg_b"

  # (b2) Abused # ratchet:exclude on SLSA @main branch must fail; valid semver tag passes
  local neg_b2="${SANDBOX_DIR}/neg-b2"
  cp -a "$repo_init" "$neg_b2"
  cat > "${neg_b2}/.github/workflows/bad-exclude.yml" <<'EOF'
name: Bad Exclude
on: push
permissions: {}
jobs:
  slsa:
    permissions:
      id-token: write
      contents: read
    uses: slsa-framework/actions/.github/workflows/attest_actions.yml@main # ratchet:exclude
EOF
  run_neg_case "b2-slsa-branch-exclude" "$neg_b2"

  # (c) Workflow uses pull_request_target
  local neg_c="${SANDBOX_DIR}/neg-c"
  cp -a "$repo_init" "$neg_c"
  cat > "${neg_c}/.github/workflows/bad-prt.yml" <<'EOF'
name: Bad PRT
on:
  pull_request_target:
    branches: [devel]
permissions: {}
jobs:
  noop:
    runs-on: ubuntu-latest
    steps:
      - run: echo "unsafe trigger"
EOF
  run_neg_case "c-pull-request-target" "$neg_c"

  # (d) run: step injects ${{ github.event.pull_request.title }}
  local neg_d="${SANDBOX_DIR}/neg-d"
  cp -a "$repo_init" "$neg_d"
  cat > "${neg_d}/.github/workflows/bad-injection.yml" <<'EOF'
name: Bad Injection
on:
  pull_request:
    branches: [devel]
permissions: {}
jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - name: Unsafe interpolation
        run: |
          echo "PR: ${{ github.event.pull_request.title }}"
EOF
  run_neg_case "d-untrusted-run-interpolation" "$neg_d"

  # (e) actions/checkout omits persist-credentials: false
  local neg_e="${SANDBOX_DIR}/neg-e"
  cp -a "$repo_init" "$neg_e"
  cat > "${neg_e}/.github/workflows/bad-checkout.yml" <<'EOF'
name: Bad Checkout
on: push
permissions: {}
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # ratchet:actions/checkout@v7.0.1
EOF
  run_neg_case "e-missing-persist-credentials-false" "$neg_e"

  # (f) Workflow omits top-level permissions: {}
  local neg_f="${SANDBOX_DIR}/neg-f"
  cp -a "$repo_init" "$neg_f"
  cat > "${neg_f}/.github/workflows/bad-perms.yml" <<'EOF'
name: Missing Perms
on: push
jobs:
  noop:
    runs-on: ubuntu-latest
    steps:
      - run: echo "missing top-level permissions"
EOF
  run_neg_case "f-missing-top-level-permissions" "$neg_f"

  # (g1) release-please-config-beta.json sets prerelease: false
  local neg_g1="${SANDBOX_DIR}/neg-g1"
  cp -a "$repo_init" "$neg_g1"
  jq '.prerelease = false' "${neg_g1}/release-please-config-beta.json" > "${neg_g1}/tmp.json"
  mv "${neg_g1}/tmp.json" "${neg_g1}/release-please-config-beta.json"
  run_neg_case "g1-beta-prerelease-false" "$neg_g1"

  # (g2) release-please-config-beta.json shares CHANGELOG.md
  local neg_g2="${SANDBOX_DIR}/neg-g2"
  cp -a "$repo_init" "$neg_g2"
  jq '.["changelog-path"] = "CHANGELOG.md"' "${neg_g2}/release-please-config-beta.json" > "${neg_g2}/tmp.json"
  mv "${neg_g2}/tmp.json" "${neg_g2}/release-please-config-beta.json"
  run_neg_case "g2-beta-shared-changelog" "$neg_g2"

  # (h) .github/CODEOWNERS missing '* @...'
  local neg_h="${SANDBOX_DIR}/neg-h"
  cp -a "$repo_init" "$neg_h"
  printf '# Empty codeowners without global rule\n' > "${neg_h}/.github/CODEOWNERS"
  run_neg_case "h-missing-global-codeowners" "$neg_h"

  # (i) Manifest Mode trap: release-type passed inside release-please-action with:
  local neg_i="${SANDBOX_DIR}/neg-i"
  cp -a "$repo_init" "$neg_i"
  sed -i 's|target-branch: devel|target-branch: devel\n          release-type: simple|' "${neg_i}/.github/workflows/release-beta.yml"
  run_neg_case "i-release-please-manifest-trap" "$neg_i"

  # (i2) release-beta.yml missing issues: write under jobs.release-please.permissions -> MUST FAIL
  local neg_i2="${SANDBOX_DIR}/neg-i2"
  cp -a "$repo_init" "$neg_i2"
  sed -i '/^[[:space:]]*issues:[[:space:]]*write/d' "${neg_i2}/.github/workflows/release-beta.yml"
  run_neg_case "i2-beta-missing-issues-write" "$neg_i2"

  # (i3) release-production.yml missing issues: write under jobs.release-please.permissions -> MUST FAIL
  local neg_i3="${SANDBOX_DIR}/neg-i3"
  cp -a "$repo_init" "$neg_i3"
  sed -i '/^[[:space:]]*issues:[[:space:]]*write/d' "${neg_i3}/.github/workflows/release-production.yml"
  run_neg_case "i3-prod-missing-issues-write" "$neg_i3"

  # (i4) release-beta.yml missing permission-issues: write on create-github-app-token -> MUST FAIL
  local neg_i4="${SANDBOX_DIR}/neg-i4"
  cp -a "$repo_init" "$neg_i4"
  sed -i '/^[[:space:]]*permission-issues:[[:space:]]*write/d' "${neg_i4}/.github/workflows/release-beta.yml"
  run_neg_case "i4-beta-missing-permission-issues-write" "$neg_i4"

  # (i5) release-production.yml missing permission-issues: write on create-github-app-token -> MUST FAIL
  local neg_i5="${SANDBOX_DIR}/neg-i5"
  cp -a "$repo_init" "$neg_i5"
  sed -i '/^[[:space:]]*permission-issues:[[:space:]]*write/d' "${neg_i5}/.github/workflows/release-production.yml"
  run_neg_case "i5-prod-missing-permission-issues-write" "$neg_i5"

  # (i6) Regression: 'permissions: # comment' on release-please/attest jobs and sequence-first '- with:' step MUST PASS
  local pos_i6="${SANDBOX_DIR}/pos-i6"
  cp -a "$repo_init" "$pos_i6"
  cat > "${pos_i6}/.github/workflows/release-beta.yml" <<'EOF'
name: Release Beta (devel)
on:
  push:
    branches: [devel]
permissions: {}
jobs:
  release-please:
    runs-on: ubuntu-latest
    permissions: # inline comment after permissions key
      contents: write
      issues: write
      pull-requests: write
    outputs:
      release_created: ${{ steps.release.outputs.release_created }}
    steps:
      - with: # sequence-first with: block
          client-id: ${{ vars.RELEASE_PLEASE_APP_CLIENT_ID }}
          private-key: ${{ secrets.RELEASE_PLEASE_APP_PRIVATE_KEY }}
          permission-contents: write
          permission-issues: write
          permission-pull-requests: write
        id: app-token
        uses: actions/create-github-app-token@acaece7d8da19e4b5d04e168913c70a76932682e # ratchet:actions/create-github-app-token@v3.5.0
      - id: release
        uses: googleapis/release-please-action@27f1e904f8f8f51ba798e71484ab92895a74d0dc # ratchet:googleapis/release-please-action@v5.0.4
        with:
          token: ${{ steps.app-token.outputs.token || github.token }}
          target-branch: devel
          config-file: release-please-config-beta.json
          manifest-file: .release-please-manifest-beta.json
  attest-provenance:
    needs: [release-please]
    if: needs.release-please.outputs.release_created == 'true'
    runs-on: ubuntu-latest
    permissions: # inline comment on attestation permissions
      id-token: write
      attestations: write
      contents: read
    steps:
      - uses: actions/attest-build-provenance@4d101475d8b20a2381f78447822ac1eab6504dd8 # ratchet:actions/attest-build-provenance@v4.2.2
        with:
          subject-path: '${{ runner.temp }}/release-artifacts/*'
EOF
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$pos_i6" --offline --codeowner example-user >/dev/null 2>&1; then
    t_pass "6f(i6-permissions-comment-and-inline-with). verify_security.sh cleanly handles 'permissions: # comment' and sequence-first '- with:'"
  else
    t_fail "6f(i6-permissions-comment-and-inline-with). verify_security.sh false-failed on 'permissions: # comment' or sequence-first '- with:'"
  fi

  # (j) Attestation job granted contents: write
  local neg_j="${SANDBOX_DIR}/neg-j"
  cp -a "$repo_init" "$neg_j"
  awk '
    /^  attest-provenance:/ { in_att = 1 }
    in_att && /^[[:space:]]*contents:[[:space:]]*read/ { sub(/read/, "write"); in_att = 0 }
    { print }
  ' "${neg_j}/.github/workflows/release-production.yml" > "${neg_j}/tmp.yml"
  mv "${neg_j}/tmp.yml" "${neg_j}/.github/workflows/release-production.yml"
  run_neg_case "j-attest-job-contents-write" "$neg_j"

  # (k) Sequence-inline `- run: |` followed by sibling `env:` secret MUST PASS (regression for run_indent)
  local pos_k="${SANDBOX_DIR}/pos-k"
  cp -a "$repo_init" "$pos_k"
  cat > "${pos_k}/.github/workflows/inline-run-env.yml" <<'EOF'
name: Inline Run With Sibling Env
on: push
permissions: {}
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: |
          set -euo pipefail
          test -n "${MY_TOKEN:-}" || true
        env:
          MY_TOKEN: ${{ secrets.MY_TOKEN }}
EOF
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$pos_k" --offline --codeowner example-user >/dev/null 2>&1; then
    t_pass "6f(k-inline-run-sibling-env). verify_security.sh cleanly allows sibling env: after '- run: |'"
  else
    t_fail "6f(k-inline-run-sibling-env). verify_security.sh false-failed on sibling env: after '- run: |'"
  fi

  # (l) Sequence-inline `- run: |` with actual secret interpolation INSIDE run block MUST FAIL
  local neg_l="${SANDBOX_DIR}/neg-l"
  cp -a "$repo_init" "$neg_l"
  cat > "${neg_l}/.github/workflows/inline-run-bad.yml" <<'EOF'
name: Inline Run Bad Interpolation
on: push
permissions: {}
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: |
          set -euo pipefail
          echo "${{ secrets.MY_TOKEN }}"
EOF
  run_neg_case "l-inline-run-secret-interp" "$neg_l"

  # (m) Function-wrapped injection containing braces `${{ format('{0}', github.event.pull_request.title) }}` MUST FAIL
  local neg_m="${SANDBOX_DIR}/neg-m"
  cp -a "$repo_init" "$neg_m"
  cat > "${neg_m}/.github/workflows/format-brace-injection.yml" <<'EOF'
name: Format Brace Injection
on:
  pull_request:
    branches: [devel]
permissions: {}
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: |
          set -euo pipefail
          echo "${{ format('{0}', github.event.pull_request.title) }}"
EOF
  run_neg_case "m-format-brace-injection" "$neg_m"

  # -------------------------------------------------------------------------
  # 6h. Nested Repository Isolation (Parent Git Repo Must Never Be Hijacked)
  # -------------------------------------------------------------------------
  local parent_repo="${SANDBOX_DIR}/parent-repo"
  local nested_uninit="${parent_repo}/uninit-subdir"
  local nested_child="${parent_repo}/nested-child"
  mkdir -p "$nested_uninit" "$nested_child"
  run_sandboxed "" git -C "$parent_repo" init -b main >/dev/null 2>&1
  run_sandboxed "" git -C "$parent_repo" remote add origin "git@github.com:example-org/parent-repo.git"
  printf 'parent root\n' > "${parent_repo}/PARENT.md"
  run_sandboxed "" git -C "$parent_repo" add PARENT.md
  run_sandboxed "" git -C "$parent_repo" commit -m "chore: parent root commit" >/dev/null 2>&1
  local parent_head_before parent_origin_before
  parent_head_before="$(git -C "$parent_repo" rev-parse HEAD)"
  parent_origin_before="$(git -C "$parent_repo" remote get-url origin)"

  # verify_security.sh on uninitialized subdir inside a parent Git repo MUST fail closed
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$nested_uninit" --offline >/dev/null 2>&1; then
    t_fail "6h. verify_security.sh should FAIL on non-root subdir inside parent Git repo"
  else
    t_pass "6h. verify_security.sh failed closed on non-root subdir inside parent Git repo"
  fi

  # init_repo.sh inside nested child dir MUST create isolated child .git without touching parent
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/init_repo.sh" \
      --dir "$nested_child" --skip-remote --non-interactive \
      --owner example-org --repo child-app --codeowner example-user >/dev/null 2>&1; then
    local parent_head_after parent_origin_after parent_has_devel=0
    parent_head_after="$(git -C "$parent_repo" rev-parse HEAD)"
    parent_origin_after="$(git -C "$parent_repo" remote get-url origin)"
    git -C "$parent_repo" show-ref --verify --quiet refs/heads/devel && parent_has_devel=1 || true

    if [[ -d "${nested_child}/.git" && \
          "$parent_head_after" == "$parent_head_before" && \
          "$parent_origin_after" == "$parent_origin_before" && \
          "$parent_has_devel" -eq 0 ]]; then
      t_pass "6h. init_repo.sh created isolated nested child .git without modifying parent repo"
    else
      t_fail "6h. init_repo.sh leaked mutations into parent repo (child_git=$([[ -d "${nested_child}/.git" ]] && echo yes || echo no), parent_devel=${parent_has_devel})"
    fi

    git -C "$nested_child" remote add origin "git@github.com:example-org/child-app.git"
    if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
        --dir "$nested_child" --offline --codeowner example-user >/dev/null 2>&1; then
      t_pass "6h. nested child repo passes verify_security.sh --offline independently"
    else
      t_fail "6h. nested child repo failed verify_security.sh --offline"
    fi
  else
    t_fail "6h. init_repo.sh failed inside nested child directory"
  fi

  # -------------------------------------------------------------------------
  # 6g. Mocked Online API Tests for verify_security.sh (WITHOUT --offline)
  # -------------------------------------------------------------------------
  local repo_online="${SANDBOX_DIR}/repo-online"
  local bare_online="${SANDBOX_DIR}/remote-online.git"
  run_sandboxed "" git init --bare "$bare_online" >/dev/null 2>&1
  cp -a "$repo_init" "$repo_online"
  git -C "$repo_online" remote set-url origin "$bare_online"
  run_sandboxed "" git -C "$repo_online" push -u origin main devel >/dev/null 2>&1
  # Switch origin URL back to strict SSH while retaining refs/remotes/origin/{main,devel}
  git -C "$repo_online" remote set-url origin "git@github.com:example-org/demo-app.git"

  write_compliant_mock_fixtures "${mock_state}/api"

  local online_out=""
  if online_out="$(run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_online" 2>&1)"; then
    t_pass "6g. verify_security.sh (online mode) PASSED on compliant mocked GitHub API responses"
  else
    t_fail "6g. verify_security.sh (online mode) failed on compliant mock:"
    printf '%s\n' "$online_out" >&2
  fi

  # Online negative 1: default_workflow_permissions = "write" -> MUST FAIL
  cat > "${mock_state}/api/actions_workflow_permissions.json" <<'EOF'
{"default_workflow_permissions":"write","can_approve_pull_request_reviews":false}
EOF
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_online" >/dev/null 2>&1; then
    t_fail "6g. online verify_security.sh should FAIL when default_workflow_permissions == 'write'"
  else
    t_pass "6g. online verify_security.sh failed closed when default_workflow_permissions == 'write'"
  fi

  # Online negative 2: sha_pinning_required = false -> MUST FAIL
  write_compliant_mock_fixtures "${mock_state}/api"
  cat > "${mock_state}/api/actions_permissions.json" <<'EOF'
{"enabled":true,"allowed_actions":"all","sha_pinning_required":false}
EOF
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_online" >/dev/null 2>&1; then
    t_fail "6g. online verify_security.sh should FAIL when sha_pinning_required == false"
  else
    t_pass "6g. online verify_security.sh failed closed when sha_pinning_required == false"
  fi

  # Online negative 3: default_branch = "main" -> MUST FAIL
  write_compliant_mock_fixtures "${mock_state}/api"
  cat > "${mock_state}/api/repo.json" <<'EOF'
{"name":"demo-app","default_branch":"main","private":false}
EOF
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_online" >/dev/null 2>&1; then
    t_fail "6g. online verify_security.sh should FAIL when remote default_branch != 'devel'"
  else
    t_pass "6g. online verify_security.sh failed closed when remote default_branch != 'devel'"
  fi

  # Online negative 4: production-release environment branch policy points to wrong branch -> MUST FAIL
  write_compliant_mock_fixtures "${mock_state}/api"
  cat > "${mock_state}/api/env_prod_policies.json" <<'EOF'
{"total_count": 1, "branch_policies": [{"id": 12, "name": "devel", "type": "branch"}]}
EOF
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_online" >/dev/null 2>&1; then
    t_fail "6g. online verify_security.sh should FAIL when production-release allows wrong branch"
  else
    t_pass "6g. online verify_security.sh failed closed when production-release allows wrong branch"
  fi

  # Online private repo fork PR policy: compliant PASS -> insecure FAIL
  write_compliant_mock_fixtures "${mock_state}/api"
  cat > "${mock_state}/api/repo.json" <<'EOF'
{"name":"demo-app","default_branch":"devel","private":true}
EOF
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_online" >/dev/null 2>&1; then
    t_pass "6g. online verify_security.sh PASSED on compliant private repo fork PR policy"
  else
    t_fail "6g. online verify_security.sh failed on compliant private repo mock"
  fi

  cat > "${mock_state}/api/fork_pr_private.json" <<'EOF'
{
  "run_workflows_from_fork_pull_requests": true,
  "send_write_tokens_to_workflows": false,
  "send_secrets_and_variables": true,
  "require_approval_for_fork_pr_workflows": true
}
EOF
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_online" >/dev/null 2>&1; then
    t_fail "6g. online verify_security.sh should FAIL when private repo sends secrets to fork PRs"
  else
    t_pass "6g. online verify_security.sh failed closed when private repo sends secrets to fork PRs"
  fi

  # Online solo-bypass flag behavior: admin bypass -> WARN without flag, PASS (0 WARN) with --allow-solo-bypass; Write bypass -> FAIL
  write_compliant_mock_fixtures "${mock_state}/api"
  jq '.bypass_actors = [{"actor_id":5,"actor_type":"RepositoryRole","bypass_mode":"always"}]' \
    "${mock_state}/api/ruleset_101.json" > "${mock_state}/api/ruleset_101.tmp"
  mv "${mock_state}/api/ruleset_101.tmp" "${mock_state}/api/ruleset_101.json"

  local bypass_json=""
  if bypass_json="$(run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" --dir "$repo_online" --json)" && \
     printf '%s' "$bypass_json" | jq -e '.summary.fail == 0 and .summary.warn >= 1' >/dev/null 2>&1; then
    t_pass "6g. online verify_security.sh emits WARN on admin bypass without --allow-solo-bypass"
  else
    t_fail "6g. online verify_security.sh did not emit expected WARN on admin bypass"
  fi

  if bypass_json="$(run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" --dir "$repo_online" --allow-solo-bypass --json)" && \
     printf '%s' "$bypass_json" | jq -e '.summary.fail == 0 and .summary.warn == 0' >/dev/null 2>&1; then
    t_pass "6g. online verify_security.sh clears admin bypass warning when --allow-solo-bypass is passed"
  else
    t_fail "6g. online verify_security.sh did not accept admin bypass with --allow-solo-bypass"
  fi

  jq '.bypass_actors = [{"actor_id":4,"actor_type":"RepositoryRole","bypass_mode":"always"}]' \
    "${mock_state}/api/ruleset_101.json" > "${mock_state}/api/ruleset_101.tmp"
  mv "${mock_state}/api/ruleset_101.tmp" "${mock_state}/api/ruleset_101.json"
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_online" --allow-solo-bypass >/dev/null 2>&1; then
    t_fail "6g. online verify_security.sh should FAIL on non-admin (Write role) bypass even with --allow-solo-bypass"
  else
    t_pass "6g. online verify_security.sh failed closed on non-admin (Write role) bypass actor"
  fi

  # Online Check 7.1: can_approve_pull_request_reviews=true -> FAIL without flag, PASS (0 WARN) with --allow-actions-pr-creation,
  # and still FAIL when default_workflow_permissions == "write" even with --allow-actions-pr-creation
  write_compliant_mock_fixtures "${mock_state}/api"
  cat > "${mock_state}/api/actions_workflow_permissions.json" <<'EOF'
{"default_workflow_permissions":"read","can_approve_pull_request_reviews":true}
EOF
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_online" >/dev/null 2>&1; then
    t_fail "6g. online verify_security.sh should FAIL when can_approve_pull_request_reviews == true without --allow-actions-pr-creation"
  else
    t_pass "6g. online verify_security.sh failed closed on can_approve_pull_request_reviews == true without --allow-actions-pr-creation"
  fi

  local pr_opt_json=""
  if pr_opt_json="$(run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_online" --allow-actions-pr-creation --json)" && \
     printf '%s' "$pr_opt_json" | jq -e '.summary.fail == 0 and .summary.warn == 0 and (.checks | any(.id == "7.1" and .status == "PASS"))' >/dev/null 2>&1; then
    t_pass "6g. online verify_security.sh accepted can_approve_pull_request_reviews == true with --allow-actions-pr-creation (0 FAIL, 0 WARN)"
  else
    t_fail "6g. online verify_security.sh failed to accept can_approve_pull_request_reviews == true with --allow-actions-pr-creation"
  fi

  cat > "${mock_state}/api/actions_workflow_permissions.json" <<'EOF'
{"default_workflow_permissions":"write","can_approve_pull_request_reviews":true}
EOF
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" \
      --dir "$repo_online" --allow-actions-pr-creation >/dev/null 2>&1; then
    t_fail "6g. online verify_security.sh should FAIL when default_workflow_permissions == 'write' even with --allow-actions-pr-creation"
  else
    t_pass "6g. online verify_security.sh still failed closed on default_workflow_permissions == 'write' with --allow-actions-pr-creation"
  fi

  # Online Check 7.1a: can_approve_pull_request_reviews=false + missing/present RELEASE_PLEASE_APP_* variable
  write_compliant_mock_fixtures "${mock_state}/api"
  local app_var_json=""
  if app_var_json="$(run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" --dir "$repo_online" --json)" && \
     printf '%s' "$app_var_json" | jq -e '.summary.fail == 0 and .summary.warn == 0' >/dev/null 2>&1; then
    t_pass "6g. online verify_security.sh emits 0 WARN when RELEASE_PLEASE_APP_CLIENT_ID is present"
  else
    t_fail "6g. online verify_security.sh emitted unexpected FAIL/WARN when RELEASE_PLEASE_APP_CLIENT_ID is present"
  fi

  cat > "${mock_state}/api/actions_variables.json" <<'EOF'
{"total_count":2,"variables":[{"name":"OTHER_VAR","value":"1"}]}
{"total_count":2,"variables":[{"name":"RELEASE_PLEASE_APP_CLIENT_ID","value":"Iv23liExampleClientId"}]}
EOF
  if app_var_json="$(run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" --dir "$repo_online" --json)" && \
     printf '%s' "$app_var_json" | jq -e '.summary.fail == 0 and .summary.warn == 0' >/dev/null 2>&1; then
    t_pass "6g. online verify_security.sh finds RELEASE_PLEASE_APP_CLIENT_ID across paginated actions/variables responses (0 WARN)"
  else
    t_fail "6g. online verify_security.sh failed to detect RELEASE_PLEASE_APP_CLIENT_ID on page 2 of paginated actions/variables"
  fi

  cat > "${mock_state}/api/actions_variables.json" <<'EOF'
{"total_count":0,"variables":[]}
EOF
  if app_var_json="$(run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" --dir "$repo_online" --json)" && \
     printf '%s' "$app_var_json" | jq -e '.summary.fail == 0 and .summary.warn >= 1 and (.checks | any(.id == "7.1a" and .status == "WARN"))' >/dev/null 2>&1; then
    t_pass "6g. online verify_security.sh emits advisory WARN (0 FAIL) when can_approve_pull_request_reviews=false and RELEASE_PLEASE_APP_* is absent"
  else
    t_fail "6g. online verify_security.sh did not emit expected advisory WARN for missing RELEASE_PLEASE_APP_* variable"
  fi

  rm -f "${mock_state}/api/actions_variables.json"
  if app_var_json="$(run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/verify_security.sh" --dir "$repo_online" --json)" && \
     printf '%s' "$app_var_json" | jq -e '.summary.fail == 0 and .summary.warn >= 1 and (.checks | any(.id == "7.1a" and .status == "WARN"))' >/dev/null 2>&1; then
    t_pass "6g. online verify_security.sh handles actions/variables 404/error gracefully with advisory WARN (0 FAIL)"
  else
    t_fail "6g. online verify_security.sh failed instead of warning gracefully on actions/variables 404/error"
  fi

  # Mocked configure_github_security.sh payload verification (default false vs --allow-actions-pr-creation true)
  write_compliant_mock_fixtures "${mock_state}/api"
  : > "${mock_state}/api_writes.log"
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/configure_github_security.sh" \
      --dir "$repo_online" --owner example-org --repo demo-app --codeowner example-user >/dev/null 2>&1; then
    local default_wf_body=""
    default_wf_body="$(awk '$1=="PUT" && $2=="repos/example-org/demo-app/actions/permissions/workflow" { $1=""; $2=""; sub(/^[[:space:]]+/, ""); print }' "${mock_state}/api_writes.log" | tail -n 1)"
    if [[ -n "$default_wf_body" ]] && \
       printf '%s' "$default_wf_body" | jq -e '.default_workflow_permissions == "read" and .can_approve_pull_request_reviews == false' >/dev/null 2>&1; then
      t_pass "6g. configure_github_security.sh sends default_workflow_permissions=read and can_approve_pull_request_reviews=false by default"
    else
      t_fail "6g. configure_github_security.sh default workflow permissions payload mismatch: '${default_wf_body}'"
    fi
  else
    t_fail "6g. configure_github_security.sh (default mode) exited non-zero under mocked gh"
  fi

  : > "${mock_state}/api_writes.log"
  if run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/configure_github_security.sh" \
      --dir "$repo_online" --owner example-org --repo demo-app --codeowner example-user --allow-actions-pr-creation >/dev/null 2>&1; then
    local optin_wf_body=""
    optin_wf_body="$(awk '$1=="PUT" && $2=="repos/example-org/demo-app/actions/permissions/workflow" { $1=""; $2=""; sub(/^[[:space:]]+/, ""); print }' "${mock_state}/api_writes.log" | tail -n 1)"
    if [[ -n "$optin_wf_body" ]] && \
       printf '%s' "$optin_wf_body" | jq -e '.default_workflow_permissions == "read" and .can_approve_pull_request_reviews == true' >/dev/null 2>&1; then
      t_pass "6g. configure_github_security.sh sends default_workflow_permissions=read and can_approve_pull_request_reviews=true with --allow-actions-pr-creation"
    else
      t_fail "6g. configure_github_security.sh --allow-actions-pr-creation payload mismatch: '${optin_wf_body}'"
    fi
  else
    t_fail "6g. configure_github_security.sh (--allow-actions-pr-creation) exited non-zero under mocked gh"
  fi

  # CLI option verification for init_repo.sh and retrofit_repo.sh (--allow-actions-pr-creation)
  local repo_opt_init="${SANDBOX_DIR}/repo-opt-init"
  local retrofit_no_apply_out=""
  if "${SKILL_ROOT}/scripts/init_repo.sh" --help | grep -Fq -- "--allow-actions-pr-creation" && \
     "${SKILL_ROOT}/scripts/retrofit_repo.sh" --help | grep -Fq -- "--allow-actions-pr-creation" && \
     run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/init_repo.sh" \
       --dir "$repo_opt_init" --skip-remote --non-interactive \
       --owner example-org --repo demo-opt --codeowner example-user --allow-actions-pr-creation >/dev/null 2>&1 && \
     retrofit_no_apply_out="$(run_sandboxed "$mock_bin" "${SKILL_ROOT}/scripts/retrofit_repo.sh" \
       --dir "$repo_opt_init" --codeowner example-user --non-interactive --allow-actions-pr-creation 2>&1)" && \
     grep -Fq -- "--allow-actions-pr-creation was passed without --apply-github-settings" <<<"$retrofit_no_apply_out" && \
     ! grep -Fq -- "run verify_security.sh --allow-actions-pr-creation" <<<"$retrofit_no_apply_out"; then
    t_pass "6g. init_repo.sh and retrofit_repo.sh document/accept --allow-actions-pr-creation and warn when --apply-github-settings is omitted"
  else
    t_fail "6g. init_repo.sh or retrofit_repo.sh failed --allow-actions-pr-creation --help, option parsing, or no-apply warning check"
  fi
}

# ---------------------------------------------------------------------------
# SUITE 7: Plugin Manifest Logo & README Local Banner Asset Verification
# ---------------------------------------------------------------------------
is_svg_asset_path() {
  local lower=""
  lower="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  [[ "$lower" == *.svg ]]
}

normalize_relative_asset_path() {
  local p="$1"
  while [[ "$p" == ./* ]]; do
    p="${p#./}"
  done
  while [[ "$p" == *//* ]]; do
    p="${p//\/\//\/}"
  done
  printf '%s' "$p"
}

is_safe_relative_asset_path() {
  local rel="$1"
  if [[ -z "$rel" || "$rel" == /* || "$rel" == *\\* || "$rel" == *$'\n'* || "$rel" == *$'\r'* ]]; then
    return 1
  fi
  if [[ "$rel" =~ ^[[:space:]]*$ || "$rel" =~ ^[A-Za-z]: ]]; then
    return 1
  fi
  if [[ "$rel" == "." || "$rel" == ".." || "$rel" == ../* || "$rel" == */.. || "$rel" == */../* ]]; then
    return 1
  fi
  return 0
}

canonicalize_existing_path() {
  local target="$1"
  if command -v realpath >/dev/null 2>&1; then
    realpath "$target" 2>/dev/null && return 0
  fi
  if command -v readlink >/dev/null 2>&1; then
    readlink -f "$target" 2>/dev/null && return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$target" 2>/dev/null && return 0
  fi
  if [[ -L "$target" ]]; then
    return 1
  fi
  local dir_part="" base_part=""
  dir_part="$(dirname "$target")"
  base_part="$(basename "$target")"
  (cd "$dir_part" && printf '%s/%s\n' "$(pwd -P)" "$base_part")
}

resolve_contained_asset_path() {
  local target_root="$1"
  local rel="$2"

  if ! is_safe_relative_asset_path "$rel"; then
    echo "Unsafe relative asset path: ${rel}" >&2
    return 1
  fi

  local root_real=""
  root_real="$(cd "$target_root" && pwd -P)"
  local candidate="${target_root}/${rel}"

  if [[ ! -f "$candidate" || ! -s "$candidate" ]]; then
    echo "Missing or empty asset: ${rel}" >&2
    return 1
  fi

  local file_real=""
  if ! file_real="$(canonicalize_existing_path "$candidate")" || [[ -z "$file_real" ]]; then
    echo "Failed to canonicalize asset path: ${rel}" >&2
    return 1
  fi

  if [[ "$file_real" != "${root_real}/"* ]]; then
    echo "Asset path resolves outside repository root: ${rel}" >&2
    return 1
  fi

  printf '%s' "$file_real"
}

validate_svg_file() {
  local svg_path="$1"
  if [[ ! -f "$svg_path" || ! -s "$svg_path" ]]; then
    return 1
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$svg_path" <<'PYEOF'
import math
import re
import sys
import xml.etree.ElementTree as ET

path = sys.argv[1]
try:
    tree = ET.parse(path)
except Exception as exc:
    print(f"XML parse error in {path}: {exc}", file=sys.stderr)
    sys.exit(1)

root = tree.getroot()
if root.tag != "{http://www.w3.org/2000/svg}svg":
    print(
        f"Expected <svg xmlns=\"http://www.w3.org/2000/svg\"> root element in {path}, got {root.tag!r}",
        file=sys.stderr,
    )
    sys.exit(1)

view_box = (root.attrib.get("viewBox") or "").strip()
parts = view_box.replace(",", " ").split()
if len(parts) != 4:
    print(f"Missing or malformed viewBox in {path}: {view_box!r}", file=sys.stderr)
    sys.exit(1)
try:
    nums = [float(p) for p in parts]
except ValueError:
    print(f"Non-numeric viewBox in {path}: {view_box!r}", file=sys.stderr)
    sys.exit(1)
if not all(math.isfinite(n) for n in nums) or nums[2] <= 0 or nums[3] <= 0:
    print(f"Invalid viewBox dimensions in {path}: {view_box!r}", file=sys.stderr)
    sys.exit(1)

disallowed_tags = {"script", "foreignobject"}
uri_attrs = {"href", "src", "action", "formaction"}
ws_ctrl_re = re.compile(r"[\x00-\x20]+")

for elem in root.iter():
    local_tag = elem.tag.split("}", 1)[-1].lower()
    if local_tag in disallowed_tags:
        print(f"Disallowed <{local_tag}> element found in SVG {path}", file=sys.stderr)
        sys.exit(1)
    for attr_name, attr_val in elem.attrib.items():
        local_attr = attr_name.split("}", 1)[-1].lower()
        if local_attr.startswith("on"):
            print(f"Disallowed event handler attribute {attr_name!r} in SVG {path}", file=sys.stderr)
            sys.exit(1)
        if local_attr in uri_attrs:
            cleaned = ws_ctrl_re.sub("", attr_val).lower()
            if (
                cleaned.startswith("javascript:")
                or cleaned.startswith("vbscript:")
                or cleaned.startswith("data:text/html")
                or cleaned.startswith("data:application/xhtml")
            ):
                print(f"Disallowed URI scheme in {attr_name!r} of SVG {path}", file=sys.stderr)
                sys.exit(1)
PYEOF
  else
    if command -v xmllint >/dev/null 2>&1; then
      if ! xmllint --noout "$svg_path" >/dev/null 2>&1; then
        echo "xmllint XML parse error in ${svg_path}" >&2
        return 1
      fi
    fi

    # Pure-awk structural XML, SVG namespace, finite positive viewBox, and active-content check
    awk '
      function is_finite_num(s) {
        return (s ~ /^[+-]?([0-9]+([.][0-9]*)?|[.][0-9]+)([eE][+-]?[0-9]+)?$/)
      }
      { doc = doc $0 "\n" }
      END {
        # Strip XML comments, processing instructions, and DOCTYPE declarations
        while (match(doc, /<!--/)) {
          pre = substr(doc, 1, RSTART - 1)
          rest = substr(doc, RSTART + 4)
          c_end = index(rest, "-->")
          if (c_end == 0) { exit 1 }
          doc = pre substr(rest, c_end + 3)
        }
        while (match(doc, /<\?/)) {
          pre = substr(doc, 1, RSTART - 1)
          rest = substr(doc, RSTART + 2)
          p_end = index(rest, "?>")
          if (p_end == 0) { exit 1 }
          doc = pre substr(rest, p_end + 2)
        }
        while (match(doc, /<!DOCTYPE/)) {
          pre = substr(doc, 1, RSTART - 1)
          rest = substr(doc, RSTART + 9)
          d_end = index(rest, ">")
          if (d_end == 0) { exit 1 }
          doc = pre substr(rest, d_end + 1)
        }

        depth = 0
        root_seen = 0
        root_closed = 0
        pos = 1
        len = length(doc)
        while (pos <= len) {
          lt = index(substr(doc, pos), "<")
          if (lt == 0) { break }
          start = pos + lt - 1
          # Scan to matching ">" outside quotes
          q = ""
          gt = 0
          for (k = start + 1; k <= len; k++) {
            ch = substr(doc, k, 1)
            if (q != "") {
              if (ch == q) { q = "" }
            } else {
              if (ch == "\"" || ch == "\047") {
                q = ch
              } else if (ch == ">") {
                gt = k
                break
              } else if (ch == "<") {
                exit 1
              }
            }
          }
          if (gt == 0 || q != "") { exit 1 }

          inner = substr(doc, start + 1, gt - start - 1)
          pos = gt + 1

          is_close = 0
          is_self = 0
          if (substr(inner, 1, 1) == "/") {
            is_close = 1
            inner = substr(inner, 2)
          }
          sub(/^[[:space:]]+/, "", inner)
          sub(/[[:space:]]+$/, "", inner)
          if (!is_close && length(inner) > 0 && substr(inner, length(inner), 1) == "/") {
            is_self = 1
            inner = substr(inner, 1, length(inner) - 1)
            sub(/[[:space:]]+$/, "", inner)
          }

          if (!match(inner, /^[A-Za-z_][A-Za-z0-9_.:-]*/)) { exit 1 }
          tag = substr(inner, RSTART, RLENGTH)
          attrs = substr(inner, RSTART + RLENGTH)
          ltag = tolower(tag)
          sub(/^.*:/, "", ltag)

          if (is_close) {
            if (attrs != "" || depth == 0 || stack[depth] != tag) { exit 1 }
            depth--
            if (depth == 0) { root_closed = 1 }
            continue
          }

          if (root_closed) { exit 1 }
          if (ltag == "script" || ltag == "foreignobject") { exit 1 }

          has_xmlns = 0
          has_vb = 0
          vb = ""
          a_rest = attrs
          while (1) {
            sub(/^[[:space:]]+/, "", a_rest)
            if (a_rest == "") { break }
            if (!match(a_rest, /^[A-Za-z_][A-Za-z0-9_.:-]*/)) { exit 1 }
            aname = substr(a_rest, RSTART, RLENGTH)
            a_rest = substr(a_rest, RSTART + RLENGTH)
            sub(/^[[:space:]]+/, "", a_rest)
            if (substr(a_rest, 1, 1) != "=") { exit 1 }
            a_rest = substr(a_rest, 2)
            sub(/^[[:space:]]+/, "", a_rest)
            aq = substr(a_rest, 1, 1)
            if (aq != "\"" && aq != "\047") { exit 1 }
            a_rest = substr(a_rest, 2)
            aq_end = index(a_rest, aq)
            if (aq_end == 0) { exit 1 }
            aval = substr(a_rest, 1, aq_end - 1)
            a_rest = substr(a_rest, aq_end + 1)

            laname = tolower(aname)
            sub(/^.*:/, "", laname)
            if (substr(laname, 1, 2) == "on") { exit 1 }
            if (laname == "href" || laname == "src" || laname == "action" || laname == "formaction") {
              cval = tolower(aval)
              gsub(/[[:space:]]+/, "", cval)
              if (cval ~ /^(javascript:|vbscript:|data:text\/html|data:application\/xhtml)/) {
                exit 1
              }
            }
            if (!root_seen) {
              if (aname == "xmlns" && aval == "http://www.w3.org/2000/svg") {
                has_xmlns = 1
              } else if (aname == "viewBox") {
                has_vb = 1
                vb = aval
              }
            }
          }

          if (!root_seen) {
            root_seen = 1
            if (tag != "svg" || !has_xmlns || !has_vb) { exit 1 }
            gsub(/,/, " ", vb)
            n = split(vb, parts, /[[:space:]]+/)
            if (n != 4) { exit 1 }
            for (i = 1; i <= 4; i++) {
              if (!is_finite_num(parts[i])) { exit 1 }
            }
            if ((parts[3] + 0) <= 0 || (parts[4] + 0) <= 0) { exit 1 }
          }

          if (is_self) {
            if (depth == 0) { root_closed = 1 }
          } else {
            depth++
            stack[depth] = tag
          }
        }

        if (!root_seen || depth != 0) { exit 1 }
      }
    ' "$svg_path"
  fi
}

extract_readme_local_images() {
  local readme="$1"
  if [[ ! -f "$readme" ]]; then
    return 0
  fi

  if command -v python3 >/dev/null 2>&1; then
    python3 - "$readme" <<'PYEOF'
import re
import sys

readme_path = sys.argv[1]
with open(readme_path, "r", encoding="utf-8") as fh:
    lines = fh.read().splitlines()


def strip_inline_code(text):
    out = []
    i = 0
    n = len(text)
    while i < n:
        if text[i] == "`":
            j = i
            while j < n and text[j] == "`":
                j += 1
            run_len = j - i
            k = j
            found = -1
            while k < n:
                if text[k] == "`":
                    m = k
                    while m < n and text[m] == "`":
                        m += 1
                    if (m - k) == run_len:
                        found = m
                        break
                    k = m
                else:
                    k += 1
            if found != -1:
                i = found
                continue
            out.append(text[i:j])
            i = j
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


open_fence_re = re.compile(r"^[ ]{0,3}(`{3,}|~{3,})(.*)$")
img_re = re.compile(r"!\[[^\]]*\]\(([^)]*)\)")
scheme_re = re.compile(r"^[a-zA-Z][a-zA-Z0-9+.-]*:")

in_fence = False
fence_char = ""
fence_len = 0

for lineno, line in enumerate(lines, 1):
    if not in_fence:
        m = open_fence_re.match(line)
        if m:
            marker, info = m.group(1), m.group(2)
            if not (marker[0] == "`" and "`" in info):
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
                continue
    else:
        close_re = re.compile(
            r"^[ ]{0,3}" + re.escape(fence_char) + r"{" + str(fence_len) + r",}[ \t]*$"
        )
        if close_re.match(line):
            in_fence = False
            fence_char = ""
            fence_len = 0
        continue

    scrubbed = strip_inline_code(line)
    for match in img_re.finditer(scrubbed):
        raw = match.group(1).strip()
        if not raw:
            print(f"Empty Markdown image target in {readme_path}:{lineno}", file=sys.stderr)
            sys.exit(1)
        if raw.startswith("<"):
            if ">" not in raw:
                print(f"Unterminated angle-bracket Markdown image target in {readme_path}:{lineno}", file=sys.stderr)
                sys.exit(1)
            target = raw[1:raw.index(">")].strip()
        else:
            target = raw.split()[0]
        target = target.split("#", 1)[0].split("?", 1)[0]
        if not target:
            print(f"Empty Markdown image target in {readme_path}:{lineno}", file=sys.stderr)
            sys.exit(1)
        if scheme_re.match(target):
            continue
        print(target)
PYEOF
  else
    awk -v fname="$readme" '
      function strip_inline_code(text,    out, i, n, j, run_len, k, m, found) {
        out = ""
        i = 1
        n = length(text)
        while (i <= n) {
          if (substr(text, i, 1) == "`") {
            j = i
            while (j <= n && substr(text, j, 1) == "`") { j++ }
            run_len = j - i
            k = j
            found = 0
            while (k <= n) {
              if (substr(text, k, 1) == "`") {
                m = k
                while (m <= n && substr(text, m, 1) == "`") { m++ }
                if ((m - k) == run_len) {
                  found = m
                  break
                }
                k = m
              } else {
                k++
              }
            }
            if (found > 0) {
              i = found
              continue
            }
            out = out substr(text, i, run_len)
            i = j
          } else {
            out = out substr(text, i, 1)
            i++
          }
        }
        return out
      }
      BEGIN { in_fence = 0; fence_char = ""; fence_len = 0 }
      {
        line = $0
        sub(/\r$/, "", line)
        if (!in_fence) {
          if (match(line, /^ ? ? ?(```+|~~~+)/)) {
            prefix = substr(line, RSTART, RLENGTH)
            sub(/^ */, "", prefix)
            fc = substr(prefix, 1, 1)
            fl = length(prefix)
            info = substr(line, RSTART + RLENGTH)
            if (!(fc == "`" && index(info, "`") > 0)) {
              in_fence = 1
              fence_char = fc
              fence_len = fl
              next
            }
          }
        } else {
          tmp = line
          sub(/^ ? ? ?/, "", tmp)
          sub(/[ \t]*$/, "", tmp)
          if (length(tmp) >= fence_len) {
            only_fc = 1
            for (ci = 1; ci <= length(tmp); ci++) {
              if (substr(tmp, ci, 1) != fence_char) {
                only_fc = 0
                break
              }
            }
            if (only_fc) {
              in_fence = 0
              fence_char = ""
              fence_len = 0
            }
          }
          next
        }

        scrubbed = strip_inline_code(line)
        rest = scrubbed
        while (match(rest, /!\[[^]]*\]\([^)]*\)/)) {
          token = substr(rest, RSTART, RLENGTH)
          rest = substr(rest, RSTART + RLENGTH)
          lp = index(token, "](")
          raw = substr(token, lp + 2, length(token) - lp - 2)
          sub(/^[[:space:]]+/, "", raw)
          sub(/[[:space:]]+$/, "", raw)
          if (raw == "") {
            printf "Empty Markdown image target in %s:%d\n", fname, NR > "/dev/stderr"
            exit 1
          }
          if (substr(raw, 1, 1) == "<") {
            gt = index(raw, ">")
            if (gt == 0) {
              printf "Unterminated angle-bracket Markdown image target in %s:%d\n", fname, NR > "/dev/stderr"
              exit 1
            }
            target = substr(raw, 2, gt - 2)
            sub(/^[[:space:]]+/, "", target)
            sub(/[[:space:]]+$/, "", target)
          } else {
            split(raw, parts, /[[:space:]]+/)
            target = parts[1]
          }
          sub(/[#?].*$/, "", target)
          if (target == "") {
            printf "Empty Markdown image target in %s:%d\n", fname, NR > "/dev/stderr"
            exit 1
          }
          if (target ~ /^[A-Za-z][A-Za-z0-9+.-]*:/) {
            continue
          }
          print target
        }
      }
    ' "$readme"
  fi
}

readme_embeds_local_image() {
  local readme="$1"
  local declared="$2"
  if [[ ! -f "$readme" || -z "$declared" ]]; then
    return 1
  fi

  local expected=""
  expected="$(normalize_relative_asset_path "$declared")"

  local extracted=""
  if ! extracted="$(extract_readme_local_images "$readme")"; then
    return 1
  fi

  local img="" norm=""
  while IFS= read -r img; do
    [[ -n "$img" ]] || continue
    norm="$(normalize_relative_asset_path "$img")"
    if [[ "$norm" == "$expected" ]]; then
      return 0
    fi
  done <<< "$extracted"
  return 1
}

validate_plugin_and_readme_assets() {
  local target_root="$1"
  local manifest="${target_root}/.antigravity-plugin/plugin.json"
  local readme="${target_root}/README.md"

  if [[ -f "$manifest" ]]; then
    if ! jq empty "$manifest" >/dev/null 2>&1; then
      echo "Invalid JSON in ${manifest}" >&2
      return 1
    fi
    local logo_type=""
    logo_type="$(jq -r 'if has("logo") and .logo != null then (.logo | type) else "absent" end' "$manifest")"
    if [[ "$logo_type" != "absent" && "$logo_type" != "string" ]]; then
      echo "Invalid non-string plugin logo field (type=${logo_type}) in ${manifest}" >&2
      return 1
    fi
    local logo_path=""
    if [[ "$logo_type" == "string" ]]; then
      logo_path="$(jq -r '.logo' "$manifest")"
      local resolved_logo=""
      if ! resolved_logo="$(resolve_contained_asset_path "$target_root" "$logo_path")"; then
        return 1
      fi
      if is_svg_asset_path "$logo_path"; then
        if ! validate_svg_file "$resolved_logo"; then
          return 1
        fi
      fi
    fi
  fi

  if [[ -f "$readme" ]]; then
    local extracted_imgs=""
    if ! extracted_imgs="$(extract_readme_local_images "$readme")"; then
      return 1
    fi

    local img="" resolved_img=""
    while IFS= read -r img; do
      [[ -n "$img" ]] || continue
      if ! resolved_img="$(resolve_contained_asset_path "$target_root" "$img")"; then
        return 1
      fi
      if is_svg_asset_path "$img"; then
        if ! validate_svg_file "$resolved_img"; then
          return 1
        fi
      fi
    done <<< "$extracted_imgs"
  fi

  return 0
}

test_suite_7_plugin_and_banner_assets() {
  t_section "Suite 7: Plugin manifest logo & README local banner asset verification"

  local manifest="${SKILL_ROOT}/.antigravity-plugin/plugin.json"
  if [[ -f "$manifest" ]]; then
    if validate_plugin_and_readme_assets "${SKILL_ROOT}"; then
      t_pass "7a. .antigravity-plugin/plugin.json logo and README local image assets validated cleanly"
    else
      t_fail "7a. Plugin manifest logo or README image asset validation failed on repository root"
    fi

    local declared_logo=""
    declared_logo="$(jq -r '.logo // empty' "$manifest")"
    if [[ -n "$declared_logo" ]] && readme_embeds_local_image "${SKILL_ROOT}/README.md" "$declared_logo"; then
      t_pass "7a. README.md embeds the plugin manifest logo asset (${declared_logo})"
    else
      t_fail "7a. README.md does not embed declared plugin logo asset '${declared_logo}'"
    fi
  else
    t_skip "7a. .antigravity-plugin/plugin.json not present in SKILL_ROOT; skipped live repo manifest check"
  fi

  local valid_svg='<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1280 640" width="1280" height="640"><rect width="1280" height="640" fill="#0d1117"/></svg>'

  # 7b. Sandbox positive: valid plugin manifest logo + README banner (./ prefix, fragment, title) + external URL + multi-backtick inline code + nested fences
  local pos_dir="${SANDBOX_DIR}/asset-pos"
  mkdir -p "${pos_dir}/.antigravity-plugin" "${pos_dir}/.github"
  printf '%s\n' "$valid_svg" > "${pos_dir}/.github/banner.svg"
  cat > "${pos_dir}/.antigravity-plugin/plugin.json" <<'EOF'
{"name":"demo-skill","logo":".github/banner.svg"}
EOF
  cat > "${pos_dir}/README.md" <<'EOF'
# Demo Skill

![Demo Banner](./.github/banner.svg#gh-dark-mode-only "Demo Title")
![Remote Badge](https://example.invalid/badge.svg)

Inline code examples: `![Single Tick](.github/does-not-exist.svg)` and ``![Double Tick](.github/does-not-exist.svg)``.

```markdown
![Ignored Fenced Image](.github/does-not-exist.svg)
```

````markdown
```text
![Ignored Nested 4-Tick Fence Image](.github/does-not-exist.svg)
````
EOF
  if validate_plugin_and_readme_assets "$pos_dir" >/dev/null 2>&1 && \
     readme_embeds_local_image "${pos_dir}/README.md" ".github/banner.svg"; then
    t_pass "7b. Valid plugin logo SVG, normalized README image, external URL, inline code spans, and nested fences passed"
  else
    t_fail "7b. Valid sandbox plugin/README fixture should have PASSED"
  fi

  # 7c. Negative: missing logo file referenced by plugin.json
  local neg_missing="${SANDBOX_DIR}/asset-neg-missing"
  mkdir -p "${neg_missing}/.antigravity-plugin"
  cat > "${neg_missing}/.antigravity-plugin/plugin.json" <<'EOF'
{"name":"demo-skill","logo":".github/missing-banner.svg"}
EOF
  if validate_plugin_and_readme_assets "$neg_missing" >/dev/null 2>&1; then
    t_fail "7c. Missing plugin logo asset should FAIL closed"
  else
    t_pass "7c. Missing plugin logo asset failed closed"
  fi

  # 7d. Negative: empty 0-byte SVG logo file
  local neg_empty="${SANDBOX_DIR}/asset-neg-empty"
  mkdir -p "${neg_empty}/.antigravity-plugin" "${neg_empty}/.github"
  : > "${neg_empty}/.github/banner.svg"
  cat > "${neg_empty}/.antigravity-plugin/plugin.json" <<'EOF'
{"name":"demo-skill","logo":".github/banner.svg"}
EOF
  if validate_plugin_and_readme_assets "$neg_empty" >/dev/null 2>&1; then
    t_fail "7d. Empty 0-byte SVG logo should FAIL closed"
  else
    t_pass "7d. Empty 0-byte SVG logo failed closed"
  fi

  # 7e. Negative: malformed XML in SVG logo
  local neg_xml="${SANDBOX_DIR}/asset-neg-xml"
  mkdir -p "${neg_xml}/.antigravity-plugin" "${neg_xml}/.github"
  printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><g></svg>\n' > "${neg_xml}/.github/banner.svg"
  cat > "${neg_xml}/.antigravity-plugin/plugin.json" <<'EOF'
{"name":"demo-skill","logo":".github/banner.svg"}
EOF
  if validate_plugin_and_readme_assets "$neg_xml" >/dev/null 2>&1; then
    t_fail "7e. Malformed XML SVG logo should FAIL closed"
  else
    t_pass "7e. Malformed XML SVG logo failed closed"
  fi

  # 7f. Negative: disallowed <script> element inside SVG
  local neg_script="${SANDBOX_DIR}/asset-neg-script"
  mkdir -p "${neg_script}/.antigravity-plugin" "${neg_script}/.github"
  printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><script>alert(1)</script></svg>\n' > "${neg_script}/.github/banner.svg"
  cat > "${neg_script}/.antigravity-plugin/plugin.json" <<'EOF'
{"name":"demo-skill","logo":".github/banner.svg"}
EOF
  if validate_plugin_and_readme_assets "$neg_script" >/dev/null 2>&1; then
    t_fail "7f. SVG containing <script> tag should FAIL closed"
  else
    t_pass "7f. SVG containing <script> tag failed closed"
  fi

  # 7g. Negative: path traversal in plugin.json logo
  local neg_trav="${SANDBOX_DIR}/asset-neg-traversal"
  mkdir -p "${neg_trav}/.antigravity-plugin"
  printf '%s\n' "$valid_svg" > "${SANDBOX_DIR}/outside.svg"
  cat > "${neg_trav}/.antigravity-plugin/plugin.json" <<'EOF'
{"name":"demo-skill","logo":"../outside.svg"}
EOF
  if validate_plugin_and_readme_assets "$neg_trav" >/dev/null 2>&1; then
    t_fail "7g. Path traversal in plugin.json logo should FAIL closed"
  else
    t_pass "7g. Path traversal in plugin.json logo failed closed"
  fi

  # 7h. Negative: broken local image reference in README.md
  local neg_readme="${SANDBOX_DIR}/asset-neg-readme"
  mkdir -p "${neg_readme}"
  cat > "${neg_readme}/README.md" <<'EOF'
# Broken README

![Broken Banner](.github/does-not-exist.svg)
EOF
  if validate_plugin_and_readme_assets "$neg_readme" >/dev/null 2>&1; then
    t_fail "7h. Broken local README image reference should FAIL closed"
  else
    t_pass "7h. Broken local README image reference failed closed"
  fi

  # 7i. Negative: non-finite viewBox dimensions (NaN / inf)
  local neg_vb="${SANDBOX_DIR}/asset-neg-viewbox"
  mkdir -p "${neg_vb}/.antigravity-plugin" "${neg_vb}/.github"
  cat > "${neg_vb}/.antigravity-plugin/plugin.json" <<'EOF'
{"name":"demo-skill","logo":".github/banner.svg"}
EOF
  printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 NaN NaN"></svg>\n' > "${neg_vb}/.github/banner.svg"
  local vb_nan_fail=0 vb_inf_fail=0
  validate_plugin_and_readme_assets "$neg_vb" >/dev/null 2>&1 || vb_nan_fail=1
  printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 inf inf"></svg>\n' > "${neg_vb}/.github/banner.svg"
  validate_plugin_and_readme_assets "$neg_vb" >/dev/null 2>&1 || vb_inf_fail=1
  if [[ "$vb_nan_fail" -eq 1 && "$vb_inf_fail" -eq 1 ]]; then
    t_pass "7i. Non-finite viewBox dimensions (NaN and inf) failed closed"
  else
    t_fail "7i. Non-finite viewBox dimensions (NaN/inf) should FAIL closed"
  fi

  # 7j. Negative: SVG missing required xmlns="http://www.w3.org/2000/svg"
  local neg_ns="${SANDBOX_DIR}/asset-neg-xmlns"
  mkdir -p "${neg_ns}/.antigravity-plugin" "${neg_ns}/.github"
  printf '<svg viewBox="0 0 100 100"><rect width="100" height="100"/></svg>\n' > "${neg_ns}/.github/banner.svg"
  cat > "${neg_ns}/.antigravity-plugin/plugin.json" <<'EOF'
{"name":"demo-skill","logo":".github/banner.svg"}
EOF
  if validate_plugin_and_readme_assets "$neg_ns" >/dev/null 2>&1; then
    t_fail "7j. SVG missing xmlns=\"http://www.w3.org/2000/svg\" should FAIL closed"
  else
    t_pass "7j. SVG missing required SVG xmlns failed closed"
  fi

  # 7k. Negative: SVG active content (onload handler, javascript: href, foreignObject)
  local neg_active="${SANDBOX_DIR}/asset-neg-active"
  mkdir -p "${neg_active}/.antigravity-plugin" "${neg_active}/.github"
  cat > "${neg_active}/.antigravity-plugin/plugin.json" <<'EOF'
{"name":"demo-skill","logo":".github/banner.svg"}
EOF
  local act_on_fail=0 act_js_fail=0 act_fo_fail=0
  printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" onload="alert(1)"></svg>\n' > "${neg_active}/.github/banner.svg"
  validate_plugin_and_readme_assets "$neg_active" >/dev/null 2>&1 || act_on_fail=1
  printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><a href="javascript:alert(1)"><rect width="10" height="10"/></a></svg>\n' > "${neg_active}/.github/banner.svg"
  validate_plugin_and_readme_assets "$neg_active" >/dev/null 2>&1 || act_js_fail=1
  printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><foreignObject width="10" height="10"></foreignObject></svg>\n' > "${neg_active}/.github/banner.svg"
  validate_plugin_and_readme_assets "$neg_active" >/dev/null 2>&1 || act_fo_fail=1
  if [[ "$act_on_fail" -eq 1 && "$act_js_fail" -eq 1 && "$act_fo_fail" -eq 1 ]]; then
    t_pass "7k. SVG active content (onload, javascript: href, foreignObject) failed closed"
  else
    t_fail "7k. SVG active content should FAIL closed (onload=${act_on_fail}, js=${act_js_fail}, foreignObject=${act_fo_fail})"
  fi

  # 7l. Negative: case-insensitive .SVG extension must still undergo SVG validation
  local neg_upper="${SANDBOX_DIR}/asset-neg-upper-svg"
  mkdir -p "${neg_upper}/.antigravity-plugin" "${neg_upper}/.github"
  printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><script>alert(1)</script></svg>\n' > "${neg_upper}/.github/banner.SVG"
  cat > "${neg_upper}/.antigravity-plugin/plugin.json" <<'EOF'
{"name":"demo-skill","logo":".github/banner.SVG"}
EOF
  if validate_plugin_and_readme_assets "$neg_upper" >/dev/null 2>&1; then
    t_fail "7l. Uppercase .SVG asset with <script> should FAIL closed"
  else
    t_pass "7l. Case-insensitive .SVG asset validation failed closed on unsafe content"
  fi

  # 7m. Negative: symlink pointing outside repository root must fail containment check
  local neg_sym="${SANDBOX_DIR}/asset-neg-symlink"
  mkdir -p "${neg_sym}/.antigravity-plugin" "${neg_sym}/.github"
  ln -s "${SANDBOX_DIR}/outside.svg" "${neg_sym}/.github/banner.svg"
  cat > "${neg_sym}/.antigravity-plugin/plugin.json" <<'EOF'
{"name":"demo-skill","logo":".github/banner.svg"}
EOF
  if validate_plugin_and_readme_assets "$neg_sym" >/dev/null 2>&1; then
    t_fail "7m. Symlink escaping repository root should FAIL closed"
  else
    t_pass "7m. Symlink escaping repository root failed closed"
  fi

  # 7n. Negative: empty/whitespace Markdown image target must fail closed (never swallow broken links)
  local neg_empty_img="${SANDBOX_DIR}/asset-neg-empty-img"
  mkdir -p "${neg_empty_img}"
  cat > "${neg_empty_img}/README.md" <<'EOF'
# Empty Image Target

![](   )
![Broken](.github/does-not-exist.svg)
EOF
  if validate_plugin_and_readme_assets "$neg_empty_img" >/dev/null 2>&1; then
    t_fail "7n. Empty/whitespace Markdown image target should FAIL closed"
  else
    t_pass "7n. Empty/whitespace Markdown image target failed closed without swallowing errors"
  fi

  # 7o. Negative: link-only or fenced-only banner mention must not satisfy readme_embeds_local_image
  local neg_embed="${SANDBOX_DIR}/asset-neg-embed"
  mkdir -p "${neg_embed}"
  cat > "${neg_embed}/README.md" <<'EOF'
# Link Only

[Banner Link](.github/banner.svg)

```markdown
![Fenced Banner](.github/banner.svg)
```
EOF
  if readme_embeds_local_image "${neg_embed}/README.md" ".github/banner.svg" >/dev/null 2>&1; then
    t_fail "7o. Non-image link or fenced mention should NOT satisfy readme_embeds_local_image"
  else
    t_pass "7o. Link-only and fenced-only banner references rejected by readme_embeds_local_image"
  fi
}

main() {
  test_suite_1_shellcheck
  test_suite_2_json
  test_suite_3_yaml
  test_suite_4_zero_hardcoding
  test_suite_5_sha_pinning_templates
  test_suite_6_sandbox
  test_suite_7_plugin_and_banner_assets

  printf '\n========================================\n'
  printf 'Test Summary: PASS=%d FAIL=%d SKIP=%d\n' "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT"
  printf '========================================\n'

  if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
  fi
  exit 0
}

main "$@"
