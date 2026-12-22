#!/usr/bin/env bash
# Fail-closed, idempotent, self-contained security auditor for hardened GitHub
# repositories provisioned by the /github-dot-github skill.
#
# Dependencies: bash, git, jq, standard POSIX coreutils (+ gh in online mode,
# optional ratchet with strict regex defense-in-depth fallback).
# Zero hardcoded usernames or organization names.

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration & CLI Defaults
# ---------------------------------------------------------------------------
TARGET_DIR="."
OFFLINE=0
OWNER=""
REPO=""
CODEOWNER=""
ALLOW_SOLO_BYPASS=0
ALLOW_ACTIONS_PR_CREATION=0
JSON_MODE=0

PASS_COUNT=0
FAIL_COUNT=0
WARN_COUNT=0

# Structured check results (parallel arrays for JSON emission without temp files)
declare -a RES_IDS=()
declare -a RES_CATS=()
declare -a RES_STATS=()
declare -a RES_MSGS=()

usage() {
  cat <<'EOF'
Usage: verify_security.sh [OPTIONS]

Fail-closed security auditor for dual-branch (devel -> main) GitHub repositories
implementing GitHub Security Lab hardening, 100% SHA pinning, dual-track
release-please, and SLSA v1.2 Build/Source Track controls.

Options:
  --dir PATH            Target repository directory (default: .)
  --offline             Skip live GitHub API and remote branch checks
  --owner OWNER         GitHub repository owner/org (default: parsed from SSH origin)
  --repo REPO           GitHub repository name (default: parsed from SSH origin)
  --codeowner USER      Expected global CODEOWNER handle (without leading @)
  --allow-solo-bypass          Treat admin-only (RepositoryRole=5) ruleset bypass as PASS
  --allow-actions-pr-creation  Accept can_approve_pull_request_reviews=true (with default_workflow_permissions=read) as PASS
  --json                       Emit machine-readable JSON report to stdout
  -h, --help                   Show this help message

Exit codes:
  0  Zero FAIL findings (WARN advisories allowed)
  1  One or more FAIL findings (fail-closed)
  2  Invalid CLI usage or missing required dependencies
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir)
      [[ $# -ge 2 ]] || { echo "Error: --dir requires a path" >&2; exit 2; }
      TARGET_DIR="$2"
      shift 2
      ;;
    --offline)
      OFFLINE=1
      shift
      ;;
    --owner)
      [[ $# -ge 2 ]] || { echo "Error: --owner requires a value" >&2; exit 2; }
      OWNER="$2"
      shift 2
      ;;
    --repo)
      [[ $# -ge 2 ]] || { echo "Error: --repo requires a value" >&2; exit 2; }
      REPO="$2"
      shift 2
      ;;
    --codeowner)
      [[ $# -ge 2 ]] || { echo "Error: --codeowner requires a value" >&2; exit 2; }
      CODEOWNER="${2#@}"
      shift 2
      ;;
    --allow-solo-bypass)
      ALLOW_SOLO_BYPASS=1
      shift
      ;;
    --allow-actions-pr-creation)
      ALLOW_ACTIONS_PR_CREATION=1
      shift
      ;;
    --json)
      JSON_MODE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Dependency Verification (Fail-Closed)
# ---------------------------------------------------------------------------
require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required dependency not found in PATH: ${cmd}" >&2
    exit 2
  fi
}

require_cmd git
require_cmd jq
require_cmd awk
require_cmd grep
if [[ "$OFFLINE" -eq 0 ]]; then
  require_cmd gh
fi

if [[ ! -d "$TARGET_DIR" ]]; then
  echo "Error: Target directory does not exist: ${TARGET_DIR}" >&2
  exit 2
fi
TARGET_DIR="$(cd "$TARGET_DIR" && pwd -P)"

# ---------------------------------------------------------------------------
# Reporting Helpers
# ---------------------------------------------------------------------------
record_result() {
  local id="$1"
  local cat="$2"
  local status="$3"
  local msg="$4"

  RES_IDS+=("$id")
  RES_CATS+=("$cat")
  RES_STATS+=("$status")
  RES_MSGS+=("$msg")

  case "$status" in
    PASS) PASS_COUNT=$((PASS_COUNT + 1)) ;;
    FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
    WARN) WARN_COUNT=$((WARN_COUNT + 1)) ;;
  esac

  if [[ "$JSON_MODE" -eq 0 ]]; then
    printf '[%-4s] [%s] %s\n' "$status" "$id" "$msg"
  fi
}

pass() { record_result "$1" "$2" "PASS" "$3"; }
fail() { record_result "$1" "$2" "FAIL" "$3"; }
warn() { record_result "$1" "$2" "WARN" "$3"; }

# Cached API responses & state shared across checks
REPO_JSON=""
REPO_PRIVATE="false"
RESOLVED_CODEOWNER=""
declare -a WORKFLOW_FILES=()
declare -a WORKFLOW_REL_FILES=()

# Execute gh api safely, capturing stdout and stderr/status without tripping set -e
GH_LAST_OUT=""
GH_LAST_ERR=""
GH_LAST_RC=0
gh_api_safe() {
  local err_file
  err_file="$(mktemp)"
  GH_LAST_OUT=""
  GH_LAST_ERR=""
  GH_LAST_RC=0
  if GH_LAST_OUT="$(gh api "$@" 2>"$err_file")"; then
    GH_LAST_RC=0
  else
    GH_LAST_RC=$?
  fi
  GH_LAST_ERR="$(cat "$err_file" 2>/dev/null || true)"
  rm -f "$err_file"
  return "$GH_LAST_RC"
}

# Collect workflow files under .github/workflows/
collect_workflows() {
  WORKFLOW_FILES=()
  WORKFLOW_REL_FILES=()
  local wf_dir="${TARGET_DIR}/.github/workflows"
  if [[ ! -d "$wf_dir" ]]; then
    return 0
  fi
  local f
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    WORKFLOW_FILES+=("$f")
    WORKFLOW_REL_FILES+=("${f#"${TARGET_DIR}/"}")
  done < <(find "$wf_dir" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) | sort)
}

# ---------------------------------------------------------------------------
# YAML Structural Helpers (Pure AWK — Zero External YAML Library Required)
# ---------------------------------------------------------------------------

# Extract top-level `on:` section (lines stripped of \r)
yaml_extract_on_block() {
  local file="$1"
  awk '
    { sub(/\r$/, "") }
    /^[[:space:]]*$/ { if (in_on) print; next }
    /^[[:space:]]*#/ { next }
    /^('\''on'\''|"on"|on):/ { in_on = 1; print; next }
    /^[^[:space:]]/ { if (in_on) exit; next }
    { if (in_on) print }
  ' "$file"
}

# Audit a single workflow file for Security Lab rules via indentation-aware AWK.
# Emits one violation per line formatted as "<file>:<line>: <reason>".
audit_workflow_security_lab() {
  local file="$1"
  awk -v fname="$file" '
    function ltrim_len(s,    m) {
      match(s, /^[[:space:]]*/)
      return RLENGTH
    }
    function block_key_indent(s) {
      if (match(s, /^[[:space:]]*-[[:space:]]+/)) return RLENGTH
      match(s, /^[[:space:]]*/)
      return RLENGTH
    }
    function flush_step(    i, ln, is_checkout, has_persist_false, has_persist_exc, bad_ref) {
      if (step_len == 0) return
      is_checkout = 0
      has_persist_false = 0
      has_persist_exc = 0
      bad_ref = 0
      for (i = 1; i <= step_len; i++) {
        ln = step_lines[i]
        if (ln ~ /^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'\'']?actions\/checkout@/) {
          is_checkout = 1
          checkout_line = step_linenos[i]
        }
        if (ln ~ /(^|[{,[[:space:]])persist-credentials:[[:space:]]*["'\'']?false["'\'']?([[:space:]]*[,}]|[[:space:]]*(#.*)?$)/) {
          has_persist_false = 1
        }
        if (ln ~ /#[[:space:]]*security:persist-credentials-required/) {
          has_persist_exc = 1
        }
        if (ln ~ /^[[:space:]]*ref:[[:space:]]*.*\$\{\{[[:space:]]*(github\.head_ref|github\.event\.pull_request\.head\.ref)/) {
          bad_ref = step_linenos[i]
        }
      }
      if (is_checkout) {
        if (!has_persist_false && !has_persist_exc) {
          printf "%s:%d: actions/checkout omits persist-credentials: false\n", fname, checkout_line
        }
        if (bad_ref > 0) {
          printf "%s:%d: actions/checkout uses mutable PR head ref instead of head.sha\n", fname, bad_ref
        }
      }
      step_len = 0
      delete step_lines
      delete step_linenos
    }
    BEGIN {
      has_top_deny_perms = 0
      in_run_block = 0
      run_indent = -1
      in_steps = 0
      steps_indent = -1
      step_item_indent = -1
      step_len = 0
    }
    {
      sub(/\r$/, "")
      line = $0
      indent = ltrim_len(line)

      # Handle active run:/script: block scalar
      if (in_run_block) {
        if (line !~ /^[[:space:]]*$/ && indent <= run_indent) {
          in_run_block = 0
          run_indent = -1
        } else {
          if (line ~ /\$\{\{([^}]|\}[^}])*(github\.event\.|github\.head_ref|inputs\.|secrets\.)([^}]|\}[^}])*\}\}/) {
            printf "%s:%d: unsafe expression interpolation inside run/script block\n", fname, NR
          }
          next
        }
      }

      # Pure blank or comment line outside run/script blocks
      if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*#/) {
        # Still capture inline security comment if inside a step
        if (in_steps && step_len > 0 && line ~ /#[[:space:]]*security:persist-credentials-required/) {
          step_len++
          step_lines[step_len] = line
          step_linenos[step_len] = NR
        }
        next
      }

      # Top-level deny-all permissions check
      if (line ~ /^permissions:[[:space:]]*\{\}[[:space:]]*(#.*)?$/) {
        has_top_deny_perms = 1
      }

      # Disallow permissions: write-all or read-all anywhere
      if (line ~ /^[[:space:]]*permissions:[[:space:]]*(write-all|read-all)([[:space:]]*(#.*)?)?$/) {
        printf "%s:%d: overly broad permissions (%s)\n", fname, NR, line
      }

      # Disallow hardcoded github.actor == "..." allowlists in YAML expressions (outside run:/script: keys)
      if (line !~ /^[[:space:]]*(-[[:space:]]+)?(run|script):([[:space:]]|$)/ &&
          (line ~ /github\.actor[[:space:]]*==[[:space:]]*["'\''][^"'\'']+["'\'']/ ||
           line ~ /["'\''][^"'\'']+["'\''][[:space:]]*==[[:space:]]*github\.actor/)) {
        printf "%s:%d: hardcoded github.actor allowlist is forbidden\n", fname, NR
      }

      # Track steps: blocks for actions/checkout auditing
      if (in_steps && indent <= steps_indent && line !~ /^[[:space:]]*-([[:space:]]|$)/) {
        flush_step()
        in_steps = 0
        steps_indent = -1
        step_item_indent = -1
      }
      if (line ~ /^[[:space:]]*steps:[[:space:]]*(#.*)?$/) {
        flush_step()
        in_steps = 1
        steps_indent = indent
        step_item_indent = -1
        next
      }
      if (in_steps) {
        if (line ~ /^[[:space:]]*-[[:space:]]/ && (step_item_indent == -1 || indent == step_item_indent)) {
          flush_step()
          step_item_indent = indent
        }
        step_len++
        step_lines[step_len] = line
        step_linenos[step_len] = NR
      }

      # Detect run: or script: key (single-line or block scalar)
      if (line ~ /^[[:space:]]*(-[[:space:]]+)?(run|script):([[:space:]]|$)/) {
        rhs = line
        sub(/^[[:space:]]*(-[[:space:]]+)?(run|script):[[:space:]]*/, "", rhs)
        if (rhs ~ /^[|>][+-]?[0-9]*[+-]?([[:space:]]*#.*)?$/) {
          in_run_block = 1
          run_indent = block_key_indent(line)
        } else {
          if (rhs ~ /\$\{\{([^}]|\}[^}])*(github\.event\.|github\.head_ref|inputs\.|secrets\.)([^}]|\}[^}])*\}\}/) {
            printf "%s:%d: unsafe expression interpolation in run/script\n", fname, NR
          }
        }
      }
    }
    END {
      flush_step()
      if (!has_top_deny_perms) {
        printf "%s:1: missing top-level '\''permissions: {}'\'' (deny-all default)\n", fname
      }
    }
  ' "$file"
}

# Inspect release-please job permissions, app-token step, and release-please-action step(s).
# Prints status lines: FOUND=0|1, HAS_RELEASE_TYPE=0|1, TARGET=..., CONFIG=..., MANIFEST=...,
# HAS_ISSUES_WRITE=0|1, HAS_APP_TOKEN=0|1, HAS_APP_TOKEN_ISSUES_WRITE=0|1
inspect_release_please_step() {
  local file="$1"
  awk '
    function ltrim_len(s) {
      match(s, /^[[:space:]]*/)
      return RLENGTH
    }
    function trim(s) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
      return s
    }
    function strip_val(v) {
      sub(/(^|[[:space:]]+)#.*$/, "", v)
      gsub(/^[[:space:]]+|["'\'']|[[:space:]]+$/, "", v)
      return v
    }
    function parse_inline_perms(job, rhs,    n, arr, i, kv, k, v) {
      gsub(/^\{|\}$/, "", rhs)
      n = split(rhs, arr, ",")
      for (i = 1; i <= n; i++) {
        if (split(arr[i], kv, ":") == 2) {
          k = trim(kv[1]); v = trim(kv[2])
          gsub(/^["'\'']|["'\'']$/, "", k)
          gsub(/^["'\'']|["'\'']$/, "", v)
          job_perm[job, k] = v
        }
      }
    }
    function check_step(    i, ln, is_rp, is_app_tok, in_with, with_ind, ind, val, step_perm_issues) {
      if (step_len == 0) return
      is_rp = 0
      is_app_tok = 0
      for (i = 1; i <= step_len; i++) {
        if (step_lines[i] ~ /^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'\'']?googleapis\/release-please-action@/) {
          is_rp = 1
        } else if (step_lines[i] ~ /^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'\'']?actions\/create-github-app-token@/) {
          is_app_tok = 1
        }
      }
      if (!is_rp && !is_app_tok) return
      if (is_rp) {
        found = 1
        rp_job = cur_job
      }
      if (is_app_tok) {
        job_has_app_token[cur_job] = 1
      }
      in_with = 0
      with_ind = -1
      step_perm_issues = ""
      for (i = 1; i <= step_len; i++) {
        ln = step_lines[i]
        ind = ltrim_len(ln)
        if (ln ~ /^[[:space:]]*(-[[:space:]]+)?with:[[:space:]]*(#.*)?$/) {
          in_with = 1
          if (match(ln, /^[[:space:]]*-[[:space:]]+/)) with_ind = RLENGTH
          else with_ind = ind
          continue
        }
        if (in_with) {
          if (ind <= with_ind) {
            in_with = 0
            continue
          }
          if (is_rp) {
            if (ln ~ /^[[:space:]]*release-type:/) {
              has_release_type = 1
            } else if (ln ~ /^[[:space:]]*target-branch:/) {
              val = ln; sub(/^[[:space:]]*target-branch:[[:space:]]*/, "", val)
              target_branch = strip_val(val)
            } else if (ln ~ /^[[:space:]]*config-file:/) {
              val = ln; sub(/^[[:space:]]*config-file:[[:space:]]*/, "", val)
              config_file = strip_val(val)
            } else if (ln ~ /^[[:space:]]*manifest-file:/) {
              val = ln; sub(/^[[:space:]]*manifest-file:[[:space:]]*/, "", val)
              manifest_file = strip_val(val)
            }
          }
          if (is_app_tok) {
            if (ln ~ /^[[:space:]]*permission-issues:/) {
              val = ln; sub(/^[[:space:]]*permission-issues:[[:space:]]*/, "", val)
              step_perm_issues = strip_val(val)
            }
          }
        }
      }
      if (is_app_tok && step_perm_issues != "write") {
        job_app_token_missing_issues[cur_job] = 1
      }
    }
    BEGIN {
      in_jobs = 0; job_indent = -1; cur_job = ""; cur_prop_indent = -1
      in_perms = 0; perms_ind = -1
      in_if = 0; if_ind = -1
      in_run = 0; run_ind = -1
      in_steps = 0; steps_ind = -1; item_ind = -1; step_len = 0
      found = 0; has_release_type = 0; rp_job = ""
      target_branch = ""; config_file = ""; manifest_file = ""
    }
    {
      sub(/\r$/, "")
      line = $0
      ind = ltrim_len(line)

      if (in_run) {
        if (line !~ /^[[:space:]]*$/ && ind <= run_ind) { in_run = 0; run_ind = -1 }
        else next
      }

      if (in_if) {
        if (line !~ /^[[:space:]]*$/ && ind <= if_ind) { in_if = 0; if_ind = -1 }
        else next
      }

      if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*#/) next

      if (!in_jobs) {
        if (line ~ /^jobs:[[:space:]]*(#.*)?$/) {
          in_jobs = 1
        }
        next
      }

      if (ind == 0) {
        check_step(); step_len = 0; delete step_lines
        in_jobs = 0; in_steps = 0; in_perms = 0; cur_job = ""
        next
      }

      if (job_indent == -1) {
        job_indent = ind
      }

      if (ind == job_indent && line ~ /^[[:space:]]*[A-Za-z0-9_-]+:[[:space:]]*(#.*)?$/) {
        check_step(); step_len = 0; delete step_lines
        cur_job = line
        sub(/^[[:space:]]*/, "", cur_job)
        sub(/:[[:space:]]*(#.*)?$/, "", cur_job)
        cur_prop_indent = -1
        in_perms = 0; perms_ind = -1
        in_steps = 0; steps_ind = -1; item_ind = -1
        next
      }

      if (cur_job == "") next

      if (cur_prop_indent == -1 && ind > job_indent) {
        cur_prop_indent = ind
      }

      if (in_perms && ind <= perms_ind) { in_perms = 0; perms_ind = -1 }
      if (in_steps && ind <= steps_ind && line !~ /^[[:space:]]*-([[:space:]]|$)/) {
        check_step(); step_len = 0; delete step_lines
        in_steps = 0; steps_ind = -1; item_ind = -1
      }

      if (in_perms) {
        s = line; sub(/(^|[[:space:]]+)#.*$/, "", s)
        if (split(s, kv, ":") >= 2) {
          k = trim(kv[1]); v = trim(kv[2])
          gsub(/^["'\'']|["'\'']$/, "", k)
          gsub(/^["'\'']|["'\'']$/, "", v)
          job_perm[cur_job, k] = v
        }
        next
      }

      if (ind == cur_prop_indent) {
        if (line ~ /^[[:space:]]*permissions:/) {
          rhs = line; sub(/^[[:space:]]*permissions:[[:space:]]*/, "", rhs); sub(/(^|[[:space:]]+)#.*$/, "", rhs); rhs = trim(rhs)
          if (rhs == "") {
            in_perms = 1; perms_ind = ind
          } else if (rhs ~ /^\{.*\}$/) {
            parse_inline_perms(cur_job, rhs)
          }
          next
        }
        if (line ~ /^[[:space:]]*if:/) {
          rhs = line; sub(/^[[:space:]]*if:[[:space:]]*/, "", rhs); rhs = trim(rhs)
          if (rhs ~ /^[|>][+-]?[0-9]*[+-]?([[:space:]]*#.*)?$/) {
            in_if = 1; if_ind = ind
          }
          next
        }
        if (line ~ /^[[:space:]]*steps:[[:space:]]*(#.*)?$/) {
          check_step(); step_len = 0; delete step_lines
          in_steps = 1; steps_ind = ind; item_ind = -1
          next
        }
      }

      if (in_steps) {
        if (line ~ /^[[:space:]]*-[[:space:]]/ && (item_ind == -1 || ind == item_ind)) {
          check_step(); step_len = 0; delete step_lines
          item_ind = ind
        }
        step_len++
        step_lines[step_len] = line
      }

      if (line ~ /^[[:space:]]*(-[[:space:]]+)?(run|script):[[:space:]]*[|>][+-]?[0-9]*[+-]?([[:space:]]*#.*)?$/) {
        in_run = 1
        if (match(line, /^[[:space:]]*-[[:space:]]+/)) run_ind = RLENGTH
        else run_ind = ind
      }
    }
    END {
      check_step()
      has_issues = (rp_job != "" && job_perm[rp_job, "issues"] == "write") ? 1 : 0
      has_app = (rp_job != "" && job_has_app_token[rp_job] == 1) ? 1 : 0
      has_app_issues = (has_app == 1 && job_app_token_missing_issues[rp_job] == 0) ? 1 : 0
      printf "FOUND=%d\nHAS_RELEASE_TYPE=%d\nTARGET=%s\nCONFIG=%s\nMANIFEST=%s\nHAS_ISSUES_WRITE=%d\nHAS_APP_TOKEN=%d\nHAS_APP_TOKEN_ISSUES_WRITE=%d\n", \
        found, has_release_type, target_branch, config_file, manifest_file, has_issues, has_app, has_app_issues
    }
  ' "$file"
}

# Verify isolated SLSA provenance/attestation job wiring in a release workflow.
# Exits 0 on compliant wiring; emits diagnostic errors to stdout and exits 1 otherwise.
audit_slsa_provenance_wiring() {
  local file="$1"
  awk '
    function ltrim_len(s) {
      match(s, /^[[:space:]]*/)
      return RLENGTH
    }
    function trim(s) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
      return s
    }
    function parse_inline_perms(job, rhs,    n, arr, i, kv, k, v) {
      gsub(/^\{|\}$/, "", rhs)
      n = split(rhs, arr, ",")
      for (i = 1; i <= n; i++) {
        if (split(arr[i], kv, ":") == 2) {
          k = trim(kv[1]); v = trim(kv[2])
          gsub(/^["'\'']|["'\'']$/, "", k)
          gsub(/^["'\'']|["'\'']$/, "", v)
          job_perm[job, k] = v
        }
      }
    }
    function has_release_gate(expr) {
      return (expr ~ /releases?_created[[:space:]]*==[[:space:]]*["'\'']true["'\'']/)
    }
    function dep_has_gate(job, depth,    n, deps, i, d) {
      if (depth > 8) return 0
      if (has_release_gate(job_if[job])) return 1
      n = split(job_needs[job], deps, ",")
      for (i = 1; i <= n; i++) {
        d = trim(deps[i])
        if (d != "" && dep_has_gate(d, depth + 1)) return 1
      }
      return 0
    }
    BEGIN {
      in_jobs = 0; job_indent = -1; cur_job = ""; cur_prop_indent = -1
      in_run = 0; run_ind = -1
      in_perms = 0; perms_ind = -1
      in_needs = 0; needs_ind = -1
      in_if = 0; if_ind = -1
      job_count = 0
    }
    {
      sub(/\r$/, "")
      line = $0
      ind = ltrim_len(line)

      if (in_run) {
        if (line !~ /^[[:space:]]*$/ && ind <= run_ind) { in_run = 0; run_ind = -1 }
        else next
      }

      if (in_if) {
        if (line !~ /^[[:space:]]*$/ && ind <= if_ind) {
          in_if = 0; if_ind = -1
        } else {
          job_if[cur_job] = job_if[cur_job] " " trim(line)
          next
        }
      }

      if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*#/) next

      if (!in_jobs) {
        if (line ~ /^jobs:[[:space:]]*(#.*)?$/) {
          in_jobs = 1
        }
        next
      }

      # Left top-level jobs: section
      if (ind == 0) {
        in_jobs = 0
        next
      }

      if (job_indent == -1) {
        job_indent = ind
      }

      # New job declaration
      if (ind == job_indent && line ~ /^[[:space:]]*[A-Za-z0-9_-]+:[[:space:]]*(#.*)?$/) {
        cur_job = line
        sub(/^[[:space:]]*/, "", cur_job)
        sub(/:[[:space:]]*(#.*)?$/, "", cur_job)
        job_order[++job_count] = cur_job
        cur_prop_indent = -1
        in_perms = 0; in_needs = 0; in_if = 0
        next
      }

      if (cur_job == "") next

      if (cur_prop_indent == -1 && ind > job_indent) {
        cur_prop_indent = ind
      }

      # Close sub-blocks on dedent
      if (in_perms && ind <= perms_ind) { in_perms = 0; perms_ind = -1 }
      if (in_needs && ind <= needs_ind) { in_needs = 0; needs_ind = -1 }

      # Job-level fields (strictly at job_indent + 2 or inside job header before steps)
      if (in_perms) {
        s = line; sub(/[[:space:]]+#.*$/, "", s)
        if (split(s, kv, ":") >= 2) {
          k = trim(kv[1]); v = trim(kv[2])
          gsub(/^["'\'']|["'\'']$/, "", k)
          gsub(/^["'\'']|["'\'']$/, "", v)
          job_perm[cur_job, k] = v
        }
        next
      }

      if (in_needs) {
        s = line; sub(/[[:space:]]+#.*$/, "", s)
        sub(/^[[:space:]]*-[[:space:]]*/, "", s)
        s = trim(s); gsub(/^["'\'']|["'\'']$/, "", s)
        if (s != "") job_needs[cur_job] = (job_needs[cur_job] == "" ? s : job_needs[cur_job] "," s)
        next
      }

      # Detect job-level permissions/needs/if at the job property indentation
      if (ind == cur_prop_indent) {
        if (line ~ /^[[:space:]]*permissions:/) {
          rhs = line; sub(/^[[:space:]]*permissions:[[:space:]]*/, "", rhs); sub(/(^|[[:space:]]+)#.*$/, "", rhs); rhs = trim(rhs)
          if (rhs == "") {
            in_perms = 1; perms_ind = ind
          } else if (rhs ~ /^\{.*\}$/) {
            parse_inline_perms(cur_job, rhs)
          }
          next
        }
        if (line ~ /^[[:space:]]*needs:/) {
          rhs = line; sub(/^[[:space:]]*needs:[[:space:]]*/, "", rhs); sub(/(^|[[:space:]]+)#.*$/, "", rhs); rhs = trim(rhs)
          if (rhs == "") {
            in_needs = 1; needs_ind = ind
          } else {
            gsub(/^\[|\]$/, "", rhs)
            gsub(/["'\''[:space:]]/, "", rhs)
            job_needs[cur_job] = (job_needs[cur_job] == "" ? rhs : job_needs[cur_job] "," rhs)
          }
          next
        }
        if (line ~ /^[[:space:]]*if:/) {
          rhs = line; sub(/^[[:space:]]*if:[[:space:]]*/, "", rhs); rhs = trim(rhs)
          if (rhs ~ /^[|>][+-]?[0-9]*[+-]?([[:space:]]*#.*)?$/) {
            in_if = 1; if_ind = ind
          } else {
            sub(/(^|[[:space:]]+)#.*$/, "", rhs)
            job_if[cur_job] = job_if[cur_job] " " rhs
          }
          next
        }
      }

      # Track uses: inside job (both job-level reusable workflow uses: and step uses:)
      if (line ~ /^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'\'']?actions\/(attest-build-provenance|attest)@/) {
        job_attest[cur_job] = "github"
      } else if (line ~ /^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'\'']?slsa-framework\/(actions|slsa-github-generator)\/\.github\/workflows\//) {
        job_attest[cur_job] = "slsa-reusable"
      } else if (line ~ /^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'\'']?googleapis\/release-please-action@/) {
        job_rp[cur_job] = 1
      }

      if (line ~ /^[[:space:]]*(-[[:space:]]+)?(run|script):[[:space:]]*[|>][+-]?[0-9]*[+-]?([[:space:]]*#.*)?$/) {
        in_run = 1
        if (match(line, /^[[:space:]]*-[[:space:]]+/)) run_ind = RLENGTH
        else run_ind = ind
      }
    }
    END {
      attest_found = 0
      errs = 0
      for (i = 1; i <= job_count; i++) {
        j = job_order[i]
        if (job_attest[j] == "") continue
        attest_found = 1

        if (job_rp[j] == 1) {
          printf "job '\''%s'\'' mixes release-please and provenance attestation (must be isolated)\n", j
          errs++
        }
        if (job_perm[j, "id-token"] != "write") {
          printf "attestation job '\''%s'\'' missing '\''id-token: write'\'' permission\n", j
          errs++
        }
        if (job_attest[j] == "github" && job_perm[j, "attestations"] != "write") {
          printf "attestation job '\''%s'\'' missing '\''attestations: write'\'' permission\n", j
          errs++
        }
        if (job_perm[j, "contents"] == "write") {
          printf "attestation job '\''%s'\'' must NOT have '\''contents: write'\''\n", j
          errs++
        } else if (job_perm[j, "contents"] != "read") {
          printf "attestation job '\''%s'\'' must set '\''contents: read'\'' (found: '\''%s'\'')\n", j, job_perm[j, "contents"]
          errs++
        }
        if (job_if[j] ~ /always\(\)/) {
          printf "attestation job '\''%s'\'' uses always() bypassing release creation gate\n", j
          errs++
        }
        if (!dep_has_gate(j, 0)) {
          printf "attestation job '\''%s'\'' is not gated on release_created == '\''true'\'' / releases_created == '\''true'\''\n", j
          errs++
        }
      }
      if (!attest_found) {
        print "no isolated provenance/attestation job (actions/attest-build-provenance or actions/attest) found"
        errs++
      }
      exit (errs == 0 ? 0 : 1)
    }
  ' "$file"
}

# ---------------------------------------------------------------------------
# CHECK 1: SSH Origin & Dual-Branch Topology
# ---------------------------------------------------------------------------
check_1_topology() {
  local cat="topology"
  local git_top=""
  git_top="$(git -C "$TARGET_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
  if [[ -z "$git_top" ]]; then
    fail "1.1" "$cat" "Target directory is not a Git repository: ${TARGET_DIR}"
    return
  fi
  local git_top_phys
  git_top_phys="$(cd "$git_top" && pwd -P)"
  if [[ "$git_top_phys" != "$TARGET_DIR" ]]; then
    fail "1.1" "$cat" "Target directory '${TARGET_DIR}' is nested inside parent Git repository '${git_top_phys}' (expected standalone repository root)"
    return
  fi

  local origin_url=""
  origin_url="$(git -C "$TARGET_DIR" remote get-url origin 2>/dev/null || true)"
  if [[ -z "$origin_url" ]]; then
    fail "1.1" "$cat" "Git remote 'origin' is not configured (expected SSH git@github.com:<owner>/<repo>.git)"
  elif [[ "$origin_url" =~ ^git@github\.com:([^/[:space:]]+)/([^/[:space:]]+)$ ]]; then
    local parsed_owner="${BASH_REMATCH[1]}"
    local parsed_repo="${BASH_REMATCH[2]%.git}"
    if [[ -z "$parsed_owner" || -z "$parsed_repo" || "$parsed_repo" == "." || "$parsed_repo" == ".." ]]; then
      fail "1.1" "$cat" "Malformed SSH origin URL: ${origin_url}"
    else
      pass "1.1" "$cat" "Git 'origin' uses strict SSH transport (${origin_url})"
      if [[ -z "$OWNER" ]]; then OWNER="$parsed_owner"; fi
      if [[ -z "$REPO" ]]; then REPO="$parsed_repo"; fi
    fi
  else
    fail "1.1" "$cat" "Git 'origin' is NOT strict SSH (found: '${origin_url}'; expected ^git@github.com:<owner>/<repo>(.git)?\$)"
  fi

  local has_main=0 has_devel=0
  git -C "$TARGET_DIR" show-ref --verify --quiet refs/heads/main && has_main=1 || true
  git -C "$TARGET_DIR" show-ref --verify --quiet refs/heads/devel && has_devel=1 || true

  if [[ "$has_main" -eq 1 && "$has_devel" -eq 1 ]]; then
    pass "1.2" "$cat" "Local dual-branch topology verified (both 'main' and 'devel' exist)"
  else
    local missing=""
    [[ "$has_main" -eq 0 ]] && missing="main"
    [[ "$has_devel" -eq 0 ]] && missing="${missing:+${missing}, }devel"
    fail "1.2" "$cat" "Missing required local branch(es): ${missing}"
  fi

  if [[ "$OFFLINE" -eq 1 ]]; then
    return
  fi

  if [[ -z "$OWNER" || -z "$REPO" ]]; then
    fail "1.3" "$cat" "Cannot verify remote branches or default branch: unable to determine owner/repo (pass --owner and --repo)"
    return
  fi

  local has_origin_main=0 has_origin_devel=0
  if git -C "$TARGET_DIR" show-ref --verify --quiet refs/remotes/origin/main; then
    has_origin_main=1
  elif gh_api_safe "repos/${OWNER}/${REPO}/branches/main"; then
    has_origin_main=1
  fi
  if git -C "$TARGET_DIR" show-ref --verify --quiet refs/remotes/origin/devel; then
    has_origin_devel=1
  elif gh_api_safe "repos/${OWNER}/${REPO}/branches/devel"; then
    has_origin_devel=1
  fi

  if [[ "$has_origin_main" -eq 1 && "$has_origin_devel" -eq 1 ]]; then
    pass "1.3" "$cat" "Remote branches 'origin/main' and 'origin/devel' exist"
  else
    local rmissing=""
    [[ "$has_origin_main" -eq 0 ]] && rmissing="origin/main"
    [[ "$has_origin_devel" -eq 0 ]] && rmissing="${rmissing:+${rmissing}, }origin/devel"
    fail "1.3" "$cat" "Missing required remote branch(es): ${rmissing}"
  fi

  if gh_api_safe "repos/${OWNER}/${REPO}"; then
    REPO_JSON="$GH_LAST_OUT"
    REPO_PRIVATE="$(printf '%s' "$REPO_JSON" | jq -r '.private // false')"
    local default_branch
    default_branch="$(printf '%s' "$REPO_JSON" | jq -r '.default_branch // empty')"
    if [[ "$default_branch" == "devel" ]]; then
      pass "1.4" "$cat" "GitHub remote default branch is 'devel'"
    else
      fail "1.4" "$cat" "GitHub remote default branch is '${default_branch:-<empty>}' (expected 'devel')"
    fi
  else
    fail "1.4" "$cat" "Failed to query GitHub repo metadata for ${OWNER}/${REPO}: ${GH_LAST_ERR}"
  fi
}

# ---------------------------------------------------------------------------
# CHECK 2: Global CODEOWNERS Governance
# ---------------------------------------------------------------------------
check_2_codeowners() {
  local cat="codeowners"
  local co_file="${TARGET_DIR}/.github/CODEOWNERS"

  if [[ ! -f "$co_file" || ! -s "$co_file" ]]; then
    fail "2.1" "$cat" ".github/CODEOWNERS is missing or empty"
    return
  fi

  # Check unresolved template placeholders
  if grep -Eq '\{\{[A-Za-z0-9_]+\}\}' "$co_file"; then
    fail "2.1" "$cat" ".github/CODEOWNERS contains unrendered template placeholder(s)"
    return
  fi

  # Resolve expected codeowner dynamically without hardcoding
  if [[ -n "$CODEOWNER" ]]; then
    RESOLVED_CODEOWNER="$CODEOWNER"
  elif [[ "$OFFLINE" -eq 0 ]]; then
    if gh_api_safe "user" --jq '.login'; then
      RESOLVED_CODEOWNER="$(printf '%s' "$GH_LAST_OUT" | tr -d '\r\n')"
    fi
    if [[ -z "$RESOLVED_CODEOWNER" ]]; then
      fail "2.1" "$cat" "Unable to resolve authenticated GitHub user via 'gh api user'; supply --codeowner USER"
      return
    fi
  fi

  if [[ -n "$RESOLVED_CODEOWNER" ]]; then
    local escaped_co
    escaped_co="$(printf '%s' "$RESOLVED_CODEOWNER" | sed -e 's/[.[\*^$()+?{|}\\]/\\&/g')"
    if grep -Eq "^[[:space:]]*\*[[:space:]]+(@[A-Za-z0-9_./-]+[[:space:]]+)*@${escaped_co}([[:space:]]*(#.*)?|[[:space:]]+.*)$" "$co_file"; then
      pass "2.1" "$cat" ".github/CODEOWNERS enforces global ownership for @${RESOLVED_CODEOWNER}"
    else
      fail "2.1" "$cat" ".github/CODEOWNERS does not match '* @${RESOLVED_CODEOWNER}'"
    fi
  else
    # Offline mode without --codeowner: enforce strict non-empty '* @<handle>' syntax
    if grep -Eq '^[[:space:]]*\*[[:space:]]+@[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?(/[A-Za-z0-9_.-]+)?([[:space:]]|$)' "$co_file"; then
      pass "2.1" "$cat" ".github/CODEOWNERS matches valid global '* @<handle>' syntax (offline)"
    else
      fail "2.1" "$cat" ".github/CODEOWNERS missing required global '* @<handle>' ownership rule"
    fi
  fi
}

# ---------------------------------------------------------------------------
# CHECK 3: main Source-Branch Gate & Rulesets
# ---------------------------------------------------------------------------
check_ruleset_bypass_actors() {
  local check_id="$1"
  local rs_name="$2"
  local rs_json="$3"
  local cat="rulesets"

  local bypass_count
  bypass_count="$(printf '%s' "$rs_json" | jq -r '(.bypass_actors // []) | length')"
  if [[ "$bypass_count" -eq 0 ]]; then
    pass "$check_id" "$cat" "Ruleset '${rs_name}' enforces strict zero-bypass (SLSA Source L4 compatible)"
    return
  fi

  local non_admin_count
  non_admin_count="$(printf '%s' "$rs_json" | jq -r '
    [(.bypass_actors // [])[] |
      select(
        (.actor_type != "OrganizationAdmin") and
        (.actor_type != "RepositoryRole" or .actor_id != 5)
      )
    ] | length
  ')"

  if [[ "$non_admin_count" -gt 0 ]]; then
    fail "$check_id" "$cat" "Ruleset '${rs_name}' grants bypass to non-admin actor(s)"
  elif [[ "$ALLOW_SOLO_BYPASS" -eq 1 ]]; then
    pass "$check_id" "$cat" "Ruleset '${rs_name}' admin-only bypass accepted via --allow-solo-bypass"
  else
    warn "$check_id" "$cat" "Ruleset '${rs_name}' allows admin bypass (pass --allow-solo-bypass for solo repos, or configure --strict-no-bypass for strict SLSA Source L4)"
  fi
}

check_3_source_gate_and_rulesets() {
  local cat="source-gate"
  local wf="${TARGET_DIR}/.github/workflows/enforce-main-source-branch.yml"

  if [[ ! -f "$wf" ]]; then
    fail "3.1" "$cat" "Missing required workflow: .github/workflows/enforce-main-source-branch.yml"
  else
    local gate_errs=()
    local on_block
    on_block="$(yaml_extract_on_block "$wf")"

    if ! printf '%s\n' "$on_block" | grep -Eq 'pull_request([[:space:]]*:|[[:space:]]*,|[[:space:]]*\]|$)'; then
      gate_errs+=("does not trigger on pull_request")
    fi
    if ! printf '%s\n' "$on_block" | grep -Eq 'branches:.*main|^[[:space:]]*-[[:space:]]*["'\'']?main["'\'']?([[:space:]]|$)'; then
      gate_errs+=("pull_request trigger does not target 'main'")
    fi
    if ! grep -Eq '^permissions:[[:space:]]*\{\}[[:space:]]*(#.*)?$' "$wf"; then
      gate_errs+=("missing top-level 'permissions: {}'")
    fi
    if grep -Ev '^[[:space:]]*#' "$wf" | grep -Eq 'uses:[[:space:]]*["'\'']?actions/checkout@'; then
      gate_errs+=("must NOT invoke actions/checkout")
    fi
    if ! grep -Ev '^[[:space:]]*#' "$wf" | grep -Eq 'BASE_REF.*([!=]=| = ).*["'\'']?main["'\'']?|["'\'']?main["'\'']?.*([!=]=| = ).*BASE_REF'; then
      gate_errs+=("missing BASE_REF == 'main' verification")
    fi
    if ! grep -Ev '^[[:space:]]*#' "$wf" | grep -Eq '(HEAD_REPO.*([!=]=| = ).*\$?\{?BASE_REPO\}?|BASE_REPO.*([!=]=| = ).*\$?\{?HEAD_REPO\}?)'; then
      gate_errs+=("missing HEAD_REPO == BASE_REPO same-repo verification")
    fi
    if ! grep -Ev '^[[:space:]]*#' "$wf" | grep -Eq 'HEAD_REF.*([!=]=| = ).*["'\'']?devel["'\'']?|["'\'']?devel["'\'']?.*([!=]=| = ).*HEAD_REF'; then
      gate_errs+=("missing HEAD_REF == 'devel' verification")
    fi
    if grep -Ev '^[[:space:]]*#' "$wf" | grep -Fq 'release-please--branches--main'; then
      if ! grep -Ev '^[[:space:]]*#' "$wf" | grep -Eq 'PR_USER_TYPE.*Bot|user\.type.*Bot|Bot'; then
        gate_errs+=("release-please--branches--main exception is not bot-gated")
      fi
    fi

    if [[ "${#gate_errs[@]}" -eq 0 ]]; then
      pass "3.1" "$cat" "enforce-main-source-branch.yml verified (pull_request -> main, permissions: {}, no checkout, BASE_REF/HEAD_REPO/HEAD_REF checks)"
    else
      local joined
      joined="$(IFS='; '; printf '%s' "${gate_errs[*]}")"
      fail "3.1" "$cat" "enforce-main-source-branch.yml failed checks: ${joined}"
    fi
  fi

  if [[ "$OFFLINE" -eq 1 ]]; then
    return
  fi

  if [[ -z "$OWNER" || -z "$REPO" ]]; then
    fail "3.2" "rulesets" "Cannot query GitHub rulesets: owner/repo unknown"
    return
  fi

  if ! gh_api_safe "repos/${OWNER}/${REPO}/rulesets"; then
    if [[ "$REPO_PRIVATE" == "true" && "$GH_LAST_ERR" == *"403"* ]]; then
      warn "3.2" "rulesets" "Repository rulesets unavailable on private GitHub Free repository (HTTP 403; upgrade plan or make public)"
    else
      fail "3.2" "rulesets" "Failed to query GET /repos/${OWNER}/${REPO}/rulesets: ${GH_LAST_ERR}"
    fi
    return
  fi

  local list_json="$GH_LAST_OUT"
  if ! printf '%s' "$list_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    fail "3.2" "rulesets" "Unexpected non-array response from GET /repos/${OWNER}/${REPO}/rulesets"
    return
  fi

  # Hydrate full ruleset details if list endpoint omitted .rules/.conditions (real GitHub API behavior)
  local hydrated_json="[]"
  local count idx item rs_id detail_json
  count="$(printf '%s' "$list_json" | jq 'length')"
  for ((idx = 0; idx < count; idx++)); do
    item="$(printf '%s' "$list_json" | jq -c ".[$idx]")"
    if printf '%s' "$item" | jq -e '(.rules != null) and (.conditions != null)' >/dev/null 2>&1; then
      hydrated_json="$(printf '%s' "$hydrated_json" | jq -c --argjson it "$item" '. + [$it]')"
    else
      rs_id="$(printf '%s' "$item" | jq -r '.id // empty')"
      if [[ -n "$rs_id" ]] && gh_api_safe "repos/${OWNER}/${REPO}/rulesets/${rs_id}"; then
        detail_json="$GH_LAST_OUT"
        hydrated_json="$(printf '%s' "$hydrated_json" | jq -c --argjson it "$detail_json" '. + [$it]')"
      else
        hydrated_json="$(printf '%s' "$hydrated_json" | jq -c --argjson it "$item" '. + [$it]')"
      fi
    fi
  done

  # 3.2: Active branch ruleset protecting refs/heads/main
  local main_rs
  main_rs="$(printf '%s' "$hydrated_json" | jq -c '
    [ .[] | select(
        .enforcement == "active" and
        (.target // "branch") == "branch" and
        ((.conditions.ref_name.include // []) | any(. == "refs/heads/main" or . == "~ALL"))
      )
    ] | (map(select(.name == "protect-main")) + .) | .[0] // empty
  ')"

  if [[ -z "$main_rs" ]]; then
    fail "3.2" "rulesets" "No active branch ruleset protecting 'refs/heads/main' found"
  else
    local main_name main_errs=()
    main_name="$(printf '%s' "$main_rs" | jq -r '.name // "unnamed"')"
    printf '%s' "$main_rs" | jq -e '(.rules // []) | any(.type == "deletion")' >/dev/null || main_errs+=("missing 'deletion' rule")
    printf '%s' "$main_rs" | jq -e '(.rules // []) | any(.type == "non_fast_forward")' >/dev/null || main_errs+=("missing 'non_fast_forward' rule")
    printf '%s' "$main_rs" | jq -e '(.rules // []) | any(.type == "pull_request" and .parameters.require_code_owner_review == true)' >/dev/null || main_errs+=("pull_request missing require_code_owner_review: true")
    printf '%s' "$main_rs" | jq -e '(.rules // []) | any(.type == "pull_request" and .parameters.dismiss_stale_reviews_on_push == true)' >/dev/null || main_errs+=("pull_request missing dismiss_stale_reviews_on_push: true")
    printf '%s' "$main_rs" | jq -e '(.rules // []) | any(.type == "required_status_checks" and ((.parameters.required_status_checks // []) | any(.context == "enforce-main-source-branch")))' >/dev/null || main_errs+=("required_status_checks missing 'enforce-main-source-branch'")

    if [[ "${#main_errs[@]}" -eq 0 ]]; then
      pass "3.2" "rulesets" "Active ruleset '${main_name}' protects 'refs/heads/main' (PR codeowner review, dismiss stale, deletion, non_fast_forward, enforce-main-source-branch)"
      if ! printf '%s' "$main_rs" | jq -e '(.rules // []) | any(.type == "required_status_checks" and ((.parameters.required_status_checks // []) | any(.context == "enforce-main-source-branch" and .integration_id == 15368)))' >/dev/null; then
        warn "3.2a" "rulesets" "Ruleset '${main_name}' check 'enforce-main-source-branch' does not pin GitHub Actions integration_id: 15368"
      fi
    else
      local joined
      joined="$(IFS='; '; printf '%s' "${main_errs[*]}")"
      fail "3.2" "rulesets" "Ruleset '${main_name}' for 'refs/heads/main' incomplete: ${joined}"
    fi
    check_ruleset_bypass_actors "3.2b" "$main_name" "$main_rs"
  fi

  # 3.3: Active branch ruleset protecting refs/heads/devel
  local devel_rs
  devel_rs="$(printf '%s' "$hydrated_json" | jq -c '
    [ .[] | select(
        .enforcement == "active" and
        (.target // "branch") == "branch" and
        ((.conditions.ref_name.include // []) | any(. == "refs/heads/devel" or . == "~DEFAULT_BRANCH" or . == "~ALL"))
      )
    ] | (map(select(.name == "protect-devel")) + .) | .[0] // empty
  ')"

  if [[ -z "$devel_rs" ]]; then
    fail "3.3" "rulesets" "No active branch ruleset protecting 'refs/heads/devel' found"
  else
    local devel_name devel_errs=()
    devel_name="$(printf '%s' "$devel_rs" | jq -r '.name // "unnamed"')"
    printf '%s' "$devel_rs" | jq -e '(.rules // []) | any(.type == "deletion")' >/dev/null || devel_errs+=("missing 'deletion' rule")
    printf '%s' "$devel_rs" | jq -e '(.rules // []) | any(.type == "non_fast_forward")' >/dev/null || devel_errs+=("missing 'non_fast_forward' rule")
    printf '%s' "$devel_rs" | jq -e '(.rules // []) | any(.type == "pull_request" and .parameters.require_code_owner_review == true)' >/dev/null || devel_errs+=("pull_request missing require_code_owner_review: true")

    if [[ "${#devel_errs[@]}" -eq 0 ]]; then
      pass "3.3" "rulesets" "Active ruleset '${devel_name}' protects 'refs/heads/devel' (PR codeowner review, deletion, non_fast_forward)"
    else
      local joined
      joined="$(IFS='; '; printf '%s' "${devel_errs[*]}")"
      fail "3.3" "rulesets" "Ruleset '${devel_name}' for 'refs/heads/devel' incomplete: ${joined}"
    fi
    check_ruleset_bypass_actors "3.3b" "$devel_name" "$devel_rs"
  fi

  # 3.4: Active tag ruleset protecting refs/tags/v* (SLSA v1.2 Source L2 tag immutability)
  local tag_rs
  tag_rs="$(printf '%s' "$hydrated_json" | jq -c '
    [ .[] | select(
        .enforcement == "active" and
        .target == "tag" and
        ((.conditions.ref_name.include // []) | any(. == "refs/tags/v*" or . == "~ALL"))
      )
    ] | (map(select(.name == "protect-release-tags")) + .) | .[0] // empty
  ')"

  if [[ -z "$tag_rs" ]]; then
    fail "3.4" "rulesets" "No active tag ruleset protecting 'refs/tags/v*' (protect-release-tags) found"
  else
    local tag_name tag_errs=()
    tag_name="$(printf '%s' "$tag_rs" | jq -r '.name // "unnamed"')"
    printf '%s' "$tag_rs" | jq -e '(.rules // []) | any(.type == "deletion")' >/dev/null || tag_errs+=("missing 'deletion' rule")
    printf '%s' "$tag_rs" | jq -e '(.rules // []) | any(.type == "update" or .type == "non_fast_forward")' >/dev/null || tag_errs+=("missing 'update'/'non_fast_forward' immutability rule")
    if [[ "${#tag_errs[@]}" -eq 0 ]]; then
      pass "3.4" "rulesets" "Active tag ruleset '${tag_name}' enforces 'refs/tags/v*' immutability"
    else
      local joined
      joined="$(IFS='; '; printf '%s' "${tag_errs[*]}")"
      fail "3.4" "rulesets" "Tag ruleset '${tag_name}' incomplete: ${joined}"
    fi
  fi
}

# ---------------------------------------------------------------------------
# CHECK 4: Dual-Track release-please Workflows & JSON Schemas
# ---------------------------------------------------------------------------
check_release_workflow() {
  local check_id="$1"
  local wf_rel="$2"
  local exp_branch="$3"
  local exp_config="$4"
  local exp_manifest="$5"
  local cat="release-please"
  local wf="${TARGET_DIR}/${wf_rel}"

  if [[ ! -f "$wf" ]]; then
    fail "$check_id" "$cat" "Missing required workflow: ${wf_rel}"
    return
  fi

  local errs=()
  if ! grep -Eq '^permissions:[[:space:]]*\{\}[[:space:]]*(#.*)?$' "$wf"; then
    errs+=("missing top-level 'permissions: {}'")
  fi

  local on_block
  on_block="$(yaml_extract_on_block "$wf")"
  if ! printf '%s\n' "$on_block" | grep -Eq "branches:.*${exp_branch}|^[[:space:]]*-[[:space:]]*[\"']?${exp_branch}[\"']?([[:space:]]|$)"; then
    errs+=("trigger does not target branch '${exp_branch}'")
  fi

  local rp_info found=0 has_rt=0 target="" cfg="" man=""
  local has_issues_write=0 has_app_token=0 has_app_token_issues_write=0
  rp_info="$(inspect_release_please_step "$wf")"
  while IFS='=' read -r k v; do
    case "$k" in
      FOUND) found="$v" ;;
      HAS_RELEASE_TYPE) has_rt="$v" ;;
      TARGET) target="$v" ;;
      CONFIG) cfg="$v" ;;
      MANIFEST) man="$v" ;;
      HAS_ISSUES_WRITE) has_issues_write="$v" ;;
      HAS_APP_TOKEN) has_app_token="$v" ;;
      HAS_APP_TOKEN_ISSUES_WRITE) has_app_token_issues_write="$v" ;;
    esac
  done <<< "$rp_info"

  if [[ "$found" -ne 1 ]]; then
    errs+=("does not invoke googleapis/release-please-action")
  else
    [[ "$has_rt" -eq 0 ]] || errs+=("passes forbidden 'release-type:' in action 'with:' block (breaks Manifest Mode!)")
    [[ "$target" == "$exp_branch" ]] || errs+=("target-branch is '${target:-<unset>}' (expected '${exp_branch}')")
    [[ "$cfg" == "$exp_config" ]] || errs+=("config-file is '${cfg:-<unset>}' (expected '${exp_config}')")
    [[ "$man" == "$exp_manifest" ]] || errs+=("manifest-file is '${man:-<unset>}' (expected '${exp_manifest}')")
    [[ "$has_issues_write" -eq 1 ]] || errs+=("release-please job missing 'issues: write' under permissions: (required by release-please to create/manage autorelease labels)")
    if [[ "$has_app_token" -eq 1 && "$has_app_token_issues_write" -ne 1 ]]; then
      errs+=("actions/create-github-app-token step missing 'permission-issues: write' (add permission-issues: write and grant Issues: Read and write to the GitHub App)")
    fi
  fi

  if [[ "${#errs[@]}" -eq 0 ]]; then
    pass "$check_id" "$cat" "${wf_rel} verified (Manifest Mode, target=${exp_branch}, config=${exp_config}, manifest=${exp_manifest}, issues: write)"
  else
    local joined
    joined="$(IFS='; '; printf '%s' "${errs[*]}")"
    fail "$check_id" "$cat" "${wf_rel} failed checks: ${joined}"
  fi
}

check_4_release_please() {
  local cat="release-please"

  check_release_workflow "4.1" ".github/workflows/release-beta.yml" \
    "devel" "release-please-config-beta.json" ".release-please-manifest-beta.json"

  check_release_workflow "4.2" ".github/workflows/release-production.yml" \
    "main" "release-please-config.json" ".release-please-manifest.json"

  # Beta config JSON
  local beta_cfg="${TARGET_DIR}/release-please-config-beta.json"
  if [[ ! -f "$beta_cfg" ]]; then
    fail "4.3" "$cat" "Missing release-please-config-beta.json"
  elif ! jq -e 'type == "object"' "$beta_cfg" >/dev/null 2>&1; then
    fail "4.3" "$cat" "release-please-config-beta.json is not a valid JSON object"
  else
    local b_errs=()
    jq -e '.versioning == "prerelease"' "$beta_cfg" >/dev/null 2>&1 || b_errs+=("versioning != 'prerelease'")
    jq -e '.prerelease == true' "$beta_cfg" >/dev/null 2>&1 || b_errs+=("prerelease != true")
    jq -e '(.["prerelease-type"] | type == "string") and (.["prerelease-type"] | startswith("beta."))' "$beta_cfg" >/dev/null 2>&1 || b_errs+=("prerelease-type must start with 'beta.' (e.g. 'beta.1')")
    jq -e '.["make-latest"] == false' "$beta_cfg" >/dev/null 2>&1 || b_errs+=("make-latest != false")
    jq -e '(.["changelog-path"] | type == "string" and length > 0 and . != "CHANGELOG.md") and ((.packages["."]["changelog-path"] // "") != "CHANGELOG.md")' "$beta_cfg" >/dev/null 2>&1 || b_errs+=("changelog-path must be non-empty and != 'CHANGELOG.md'")

    if [[ "${#b_errs[@]}" -eq 0 ]]; then
      pass "4.3" "$cat" "release-please-config-beta.json schema verified (prerelease beta.*, isolated changelog, make-latest=false)"
    else
      local joined
      joined="$(IFS='; '; printf '%s' "${b_errs[*]}")"
      fail "4.3" "$cat" "release-please-config-beta.json invalid: ${joined}"
    fi
  fi

  # Production config JSON
  local prod_cfg="${TARGET_DIR}/release-please-config.json"
  if [[ ! -f "$prod_cfg" ]]; then
    fail "4.4" "$cat" "Missing release-please-config.json"
  elif ! jq -e 'type == "object"' "$prod_cfg" >/dev/null 2>&1; then
    fail "4.4" "$cat" "release-please-config.json is not a valid JSON object"
  else
    local p_errs=()
    jq -e '.versioning == "default"' "$prod_cfg" >/dev/null 2>&1 || p_errs+=("versioning != 'default'")
    jq -e '.prerelease == false' "$prod_cfg" >/dev/null 2>&1 || p_errs+=("prerelease != false")
    jq -e '.["make-latest"] == true' "$prod_cfg" >/dev/null 2>&1 || p_errs+=("make-latest != true")
    jq -e '.["changelog-path"] == "CHANGELOG.md"' "$prod_cfg" >/dev/null 2>&1 || p_errs+=("changelog-path != 'CHANGELOG.md'")

    if [[ "${#p_errs[@]}" -eq 0 ]]; then
      pass "4.4" "$cat" "release-please-config.json schema verified (default versioning, prerelease=false, make-latest=true, CHANGELOG.md)"
    else
      local joined
      joined="$(IFS='; '; printf '%s' "${p_errs[*]}")"
      fail "4.4" "$cat" "release-please-config.json invalid: ${joined}"
    fi
  fi

  # Manifest JSON files
  local m_beta="${TARGET_DIR}/.release-please-manifest-beta.json"
  local m_prod="${TARGET_DIR}/.release-please-manifest.json"
  local m_errs=()
  if [[ ! -f "$m_beta" ]] || ! jq -e 'type == "object"' "$m_beta" >/dev/null 2>&1; then
    m_errs+=(".release-please-manifest-beta.json missing or invalid JSON object")
  fi
  if [[ ! -f "$m_prod" ]] || ! jq -e 'type == "object"' "$m_prod" >/dev/null 2>&1; then
    m_errs+=(".release-please-manifest.json missing or invalid JSON object")
  fi
  if [[ "${#m_errs[@]}" -eq 0 ]]; then
    pass "4.5" "$cat" "Both .release-please-manifest-beta.json and .release-please-manifest.json are valid JSON objects"
  else
    local joined
    joined="$(IFS='; '; printf '%s' "${m_errs[*]}")"
    fail "4.5" "$cat" "Release manifest validation failed: ${joined}"
  fi
}

# ---------------------------------------------------------------------------
# CHECK 5: 100% Immutable 40-Char Commit-SHA Pinning (ratchet + Regex)
# ---------------------------------------------------------------------------
check_5_sha_pinning() {
  local cat="sha-pinning"

  if [[ "${#WORKFLOW_FILES[@]}" -eq 0 ]]; then
    fail "5.1" "$cat" "No workflow files found under .github/workflows/"
    return
  fi

  # 5.1: ratchet lint (run from repo root with relative paths for Podman wrapper compatibility)
  if command -v ratchet >/dev/null 2>&1; then
    local ratchet_out="" ratchet_rc=0 cleaned_out=""
    ratchet_out="$(cd "$TARGET_DIR" && ratchet lint "${WORKFLOW_REL_FILES[@]}" </dev/null 2>&1)" || ratchet_rc=$?
    cleaned_out="$(printf '%s\n' "$ratchet_out" | tr -d '\r' | grep -Ev '^WARN\[[0-9]+\] The input device is not a TTY' || true)"
    if [[ "$ratchet_rc" -eq 0 ]]; then
      pass "5.1" "$cat" "ratchet lint passed across ${#WORKFLOW_REL_FILES[@]} workflow file(s)"
    else
      local summary_line
      summary_line="$(printf '%s\n' "$cleaned_out" | grep -v '^[[:space:]]*$' | head -n 5 | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
      fail "5.1" "$cat" "ratchet lint failed (exit ${ratchet_rc}): ${summary_line:-unpinned reference detected}"
    fi
  else
    warn "5.1" "$cat" "ratchet binary not found in PATH (relying on strict fail-closed regex defense-in-depth)"
  fi

  # 5.2: Regex defense-in-depth audit across EVERY non-local uses: line (outside run:/script: blocks)
  local violations="" wf wf_rel wf_v
  for wf in "${WORKFLOW_FILES[@]}"; do
    wf_rel="${wf#"${TARGET_DIR}/"}"
    wf_v="$(awk -v fname="$wf_rel" '
      function ltrim_len(s) {
        match(s, /^[[:space:]]*/)
        return RLENGTH
      }
      BEGIN { in_run = 0; run_ind = -1 }
      {
        sub(/\r$/, "")
        line = $0
        ind = ltrim_len(line)
        if (in_run) {
          if (line !~ /^[[:space:]]*$/ && ind <= run_ind) { in_run = 0; run_ind = -1 }
          else next
        }
        if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*#/) next

        if (line ~ /^[[:space:]]*(-[[:space:]]+)?(run|script):[[:space:]]*[|>][+-]?[0-9]*[+-]?([[:space:]]*#.*)?$/) {
          in_run = 1
          if (match(line, /^[[:space:]]*-[[:space:]]+/)) run_ind = RLENGTH
          else run_ind = ind
          next
        }

        if (line ~ /^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*/) {
          rest = line
          sub(/^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*/, "", rest)

          comment = ""
          ref = rest
          if (match(rest, /[[:space:]]+#.*$/)) {
            comment = substr(rest, RSTART)
            ref = substr(rest, 1, RSTART - 1)
          }
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", ref)
          gsub(/^["'\'']|["'\'']$/, "", ref)

          # Local actions (./...) are exempt
          if (ref ~ /^\.\//) next

          # Reject dynamic expression interpolation in uses:
          if (ref ~ /\$\{\{/) {
            printf "%s:%d: dynamic expression in uses: (%s)\n", fname, NR, ref
            next
          }

          # Docker references require sha256 digest
          if (ref ~ /^docker:\/\//) {
            if (ref !~ /@sha256:[0-9a-f]{64}$/) {
              printf "%s:%d: unpinned docker uses: (%s)\n", fname, NR, ref
            }
            next
          }

          # Standard 40-char lowercase commit SHA pin
          if (ref ~ /@[0-9a-f]{40}$/) next

          # Strictly scoped SLSA reusable workflow semver tag exception with # ratchet:exclude
          if (comment ~ /#[[:space:]]*ratchet:exclude([[:space:]]|$)/ &&
              ref ~ /^slsa-framework\/(actions|slsa-github-generator)\/\.github\/workflows\/[^@]+@v[0-9]+\.[0-9]+\.[0-9]+$/) {
            next
          }

          printf "%s:%d: unpinned or non-40-char-SHA uses: (%s)\n", fname, NR, ref
        }
      }
    ' "$wf")"
    if [[ -n "$wf_v" ]]; then
      violations="${violations:+${violations}; }$(printf '%s' "$wf_v" | tr '\n' '; ' | sed 's/;[[:space:]]*$//')"
    fi
  done

  if [[ -z "$violations" ]]; then
    pass "5.2" "$cat" "Regex defense-in-depth verified 100% immutable 40-char SHA pinning across ${#WORKFLOW_FILES[@]} workflow(s)"
  else
    fail "5.2" "$cat" "Unpinned action reference(s): ${violations}"
  fi
}

# ---------------------------------------------------------------------------
# CHECK 6: GitHub Security Lab (All 4 Guides) Static Audit
# ---------------------------------------------------------------------------
check_6_security_lab() {
  local cat="security-lab"

  if [[ "${#WORKFLOW_FILES[@]}" -eq 0 ]]; then
    fail "6.1" "$cat" "No workflow files found under .github/workflows/"
    return
  fi

  local trigger_errs=()
  local static_errs=()
  local wf wf_rel on_block v

  for wf in "${WORKFLOW_FILES[@]}"; do
    wf_rel="${wf#"${TARGET_DIR}/"}"
    on_block="$(yaml_extract_on_block "$wf")"

    # Ban pull_request_target
    if printf '%s\n' "$on_block" | grep -Eq '(^|[^A-Za-z0-9_])pull_request_target([^A-Za-z0-9_]|$)'; then
      trigger_errs+=("${wf_rel}: forbidden 'pull_request_target' trigger")
    fi

    # Ban issue_comment + actions/checkout
    if printf '%s\n' "$on_block" | grep -Eq '(^|[^A-Za-z0-9_])issue_comment([^A-Za-z0-9_]|$)'; then
      if grep -Ev '^[[:space:]]*#' "$wf" | grep -Eq 'uses:[[:space:]]*["'\'']?actions/checkout@'; then
        trigger_errs+=("${wf_rel}: forbidden 'issue_comment' trigger combined with actions/checkout")
      fi
    fi

    # Ban unguarded workflow_run
    if printf '%s\n' "$on_block" | grep -Eq '(^|[^A-Za-z0-9_])workflow_run([^A-Za-z0-9_]|$)'; then
      local wr_ok=1
      printf '%s\n' "$on_block" | grep -Eq 'branches:' || wr_ok=0
      grep -Ev '^[[:space:]]*#' "$wf" | grep -Eq 'github\.event\.workflow_run\.(conclusion|event|head_repository\.full_name)' || wr_ok=0
      if grep -Ev '^[[:space:]]*#' "$wf" | grep -Eq 'actions/download-artifact@'; then
        grep -Ev '^[[:space:]]*#' "$wf" | grep -Eq 'path:[[:space:]]*.*runner\.temp' || wr_ok=0
        if grep -Ev '^[[:space:]]*#' "$wf" | grep -Eq 'digest-mismatch:[[:space:]]*ignore'; then
          wr_ok=0
        fi
      fi
      if [[ "$wr_ok" -eq 0 ]]; then
        trigger_errs+=("${wf_rel}: unguarded 'workflow_run' trigger (requires branches filter, conclusion/event gate, and runner.temp artifact isolation)")
      fi
    fi

    # Static AST/indentation audit: permissions: {}, persist-credentials: false, untrusted ${{ }}, actor allowlists
    v="$(audit_workflow_security_lab "$wf")"
    if [[ -n "$v" ]]; then
      while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        static_errs+=("${line#"${TARGET_DIR}/"}")
      done <<< "$v"
    fi
  done

  if [[ "${#trigger_errs[@]}" -eq 0 ]]; then
    pass "6.1" "$cat" "Zero dangerous workflow triggers (pull_request_target, issue_comment+checkout, unguarded workflow_run)"
  else
    local joined
    joined="$(IFS='; '; printf '%s' "${trigger_errs[*]}")"
    fail "6.1" "$cat" "Dangerous workflow trigger violation(s): ${joined}"
  fi

  if [[ "${#static_errs[@]}" -eq 0 ]]; then
    pass "6.2" "$cat" "All ${#WORKFLOW_FILES[@]} workflow(s) pass Security Lab static audit (permissions: {}, persist-credentials: false, zero untrusted run interpolation, zero hardcoded actor allowlists)"
  else
    local joined
    joined="$(IFS='; '; printf '%s' "${static_errs[*]}")"
    fail "6.2" "$cat" "Security Lab static violation(s): ${joined}"
  fi
}

# ---------------------------------------------------------------------------
# CHECK 7: Live GitHub Actions Permissions & Protected Environments (Online)
# ---------------------------------------------------------------------------
check_7_actions_and_environments() {
  local cat="github-actions"

  if [[ "$OFFLINE" -eq 1 ]]; then
    return
  fi

  if [[ -z "$OWNER" || -z "$REPO" ]]; then
    fail "7.1" "$cat" "Cannot verify live GitHub Actions permissions/environments: owner/repo unknown"
    return
  fi

  # 7.1: Workflow default permissions
  if gh_api_safe "repos/${OWNER}/${REPO}/actions/permissions/workflow"; then
    local wf_perm can_approve
    wf_perm="$(printf '%s' "$GH_LAST_OUT" | jq -r '.default_workflow_permissions // empty')"
    can_approve="$(printf '%s' "$GH_LAST_OUT" | jq -r 'if .can_approve_pull_request_reviews == false then "false" else "true" end')"
    if [[ "$wf_perm" != "read" ]]; then
      fail "7.1" "$cat" "Actions workflow permissions insecure (default_workflow_permissions='${wf_perm}', expected 'read'; can_approve_pull_request_reviews='${can_approve}')"
    elif [[ "$can_approve" == "false" ]]; then
      pass "7.1" "$cat" "Actions workflow permissions hardened (default=read, can_approve_pull_request_reviews=false)"
      if [[ -f "${TARGET_DIR}/.github/workflows/release-beta.yml" || -f "${TARGET_DIR}/.github/workflows/release-production.yml" ]]; then
        if gh_api_safe --paginate "repos/${OWNER}/${REPO}/actions/variables"; then
          if ! printf '%s' "$GH_LAST_OUT" | jq -se 'map(.variables // []) | add // [] | any(.name == "RELEASE_PLEASE_APP_CLIENT_ID" or .name == "RELEASE_PLEASE_APP_ID")' >/dev/null 2>&1; then
            warn "7.1a" "$cat" "can_approve_pull_request_reviews=false blocks GITHUB_TOKEN PR creation and neither RELEASE_PLEASE_APP_CLIENT_ID nor RELEASE_PLEASE_APP_ID is set in repo Actions variables (if not configured at org level, release-please PR creation will fail 403; configure a scoped GitHub App with Contents, Issues, and Pull requests: Read and write, or opt in with --allow-actions-pr-creation)"
          fi
        else
          local vars_err
          vars_err="$(printf '%s' "$GH_LAST_ERR" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
          warn "7.1a" "$cat" "Could not inspect repos/${OWNER}/${REPO}/actions/variables (${vars_err:-API error}); verify RELEASE_PLEASE_APP_CLIENT_ID/RELEASE_PLEASE_APP_ID + RELEASE_PLEASE_APP_PRIVATE_KEY are configured (repo or org level) because can_approve_pull_request_reviews=false blocks GITHUB_TOKEN PR creation"
        fi
      fi
    elif [[ "$ALLOW_ACTIONS_PR_CREATION" -eq 1 ]]; then
      pass "7.1" "$cat" "Actions workflow permissions accepted via --allow-actions-pr-creation (default=read, can_approve_pull_request_reviews=true; CODEOWNERS still guards approvals; note GITHUB_TOKEN PRs do not auto-trigger required pull_request checks)"
    else
      fail "7.1" "$cat" "Actions workflow permissions allow GITHUB_TOKEN PR creation/approval (default_workflow_permissions='${wf_perm}', can_approve_pull_request_reviews='true'; set can_approve_pull_request_reviews=false and configure a scoped release-please GitHub App, or pass --allow-actions-pr-creation if intentionally opting in)"
    fi
  else
    fail "7.1" "$cat" "Failed to query GET /repos/${OWNER}/${REPO}/actions/permissions/workflow: ${GH_LAST_ERR}"
  fi

  # 7.2: Native SHA pinning requirement
  if gh_api_safe "repos/${OWNER}/${REPO}/actions/permissions"; then
    local sha_req
    sha_req="$(printf '%s' "$GH_LAST_OUT" | jq -r '.sha_pinning_required // false')"
    if [[ "$sha_req" == "true" ]]; then
      pass "7.2" "$cat" "GitHub native Actions SHA pinning enabled (sha_pinning_required=true)"
    else
      fail "7.2" "$cat" "GitHub native Actions SHA pinning disabled (sha_pinning_required=${sha_req})"
    fi
  else
    fail "7.2" "$cat" "Failed to query GET /repos/${OWNER}/${REPO}/actions/permissions: ${GH_LAST_ERR}"
  fi

  # 7.3: Fork PR contributor/workflow approval (public vs private split)
  if [[ "$REPO_PRIVATE" == "true" ]]; then
    if gh_api_safe "repos/${OWNER}/${REPO}/actions/permissions/fork-pr-workflows-private-repos"; then
      local req_app send_wt send_sec
      req_app="$(printf '%s' "$GH_LAST_OUT" | jq -r 'if .require_approval_for_fork_pr_workflows == true then "true" else "false" end')"
      send_wt="$(printf '%s' "$GH_LAST_OUT" | jq -r 'if .send_write_tokens_to_workflows == false then "false" else "true" end')"
      send_sec="$(printf '%s' "$GH_LAST_OUT" | jq -r 'if .send_secrets_and_variables == false then "false" else "true" end')"
      if [[ "$req_app" == "true" && "$send_wt" == "false" && "$send_sec" == "false" ]]; then
        pass "7.3" "$cat" "Private repo fork PR workflow policy hardened (approval required, no write tokens/secrets)"
      else
        fail "7.3" "$cat" "Private repo fork PR policy insecure (require_approval=${req_app}, send_write_tokens=${send_wt}, send_secrets=${send_sec})"
      fi
    else
      fail "7.3" "$cat" "Failed to query private fork PR workflow permissions: ${GH_LAST_ERR}"
    fi
  else
    if gh_api_safe "repos/${OWNER}/${REPO}/actions/permissions/fork-pr-contributor-approval"; then
      local policy
      policy="$(printf '%s' "$GH_LAST_OUT" | jq -r '.approval_policy // empty')"
      if [[ "$policy" == "all_external_contributors" ]]; then
        pass "7.3" "$cat" "Public repo fork PR approval policy is 'all_external_contributors'"
      else
        fail "7.3" "$cat" "Public repo fork PR approval policy is '${policy:-<empty>}' (expected 'all_external_contributors')"
      fi
    else
      fail "7.3" "$cat" "Failed to query public fork PR contributor approval policy: ${GH_LAST_ERR}"
    fi
  fi

  # 7.4 & 7.5: Protected Environments (beta-release -> devel, production-release -> main)
  local env_spec env_name exp_branch idx_id=4
  for env_spec in "beta-release:devel" "production-release:main"; do
    env_name="${env_spec%%:*}"
    exp_branch="${env_spec#*:}"
    local cid="7.${idx_id}"
    idx_id=$((idx_id + 1))

    if ! gh_api_safe "repos/${OWNER}/${REPO}/environments/${env_name}"; then
      if [[ "$REPO_PRIVATE" == "true" && "$GH_LAST_ERR" == *"403"* ]]; then
        warn "$cid" "environments" "Environment '${env_name}' gated by GitHub plan on private repository (HTTP 403)"
      else
        fail "$cid" "environments" "Protected environment '${env_name}' not found or inaccessible: ${GH_LAST_ERR}"
      fi
      continue
    fi

    local env_json="$GH_LAST_OUT"
    local env_errs=()
    if ! printf '%s' "$env_json" | jq -e '(.protection_rules // []) | any(.type == "required_reviewers" and ((.reviewers // []) | length >= 1))' >/dev/null 2>&1; then
      env_errs+=("missing 'required_reviewers' protection rule")
    fi
    if ! printf '%s' "$env_json" | jq -e '.deployment_branch_policy.custom_branch_policies == true' >/dev/null 2>&1; then
      env_errs+=("deployment_branch_policy.custom_branch_policies != true")
    fi

    if gh_api_safe "repos/${OWNER}/${REPO}/environments/${env_name}/deployment-branch-policies"; then
      local pol_json="$GH_LAST_OUT"
      if ! printf '%s' "$pol_json" | jq -e --arg br "$exp_branch" '
        (.branch_policies // []) as $bp |
        ($bp | length >= 1) and
        ($bp | all(.name == $br and (.type // "branch") == "branch"))
      ' >/dev/null 2>&1; then
        local actual_pols
        actual_pols="$(printf '%s' "$pol_json" | jq -rc '[(.branch_policies // [])[] | "\(.type // "branch"):\(.name)"] | join(",")')"
        env_errs+=("deployment branch policies [${actual_pols:-none}] do not strictly match branch '${exp_branch}'")
      fi
    else
      env_errs+=("failed to fetch deployment branch policies: ${GH_LAST_ERR}")
    fi

    if [[ "${#env_errs[@]}" -eq 0 ]]; then
      pass "$cid" "environments" "Environment '${env_name}' protected (required_reviewers + strict branch policy '${exp_branch}')"
    else
      local joined
      joined="$(IFS='; '; printf '%s' "${env_errs[*]}")"
      fail "$cid" "environments" "Environment '${env_name}' failed checks: ${joined}"
    fi
  done
}

# ---------------------------------------------------------------------------
# CHECK 8: SLSA v1.2 Provenance Job Wiring & SECURITY.md Verification Guide
# ---------------------------------------------------------------------------
check_8_slsa_and_security_md() {
  local cat="slsa-v1.2"
  local wf_rel wf_path err_out

  local idx=1
  for wf_rel in ".github/workflows/release-production.yml" ".github/workflows/release-beta.yml"; do
    wf_path="${TARGET_DIR}/${wf_rel}"
    local cid="8.${idx}"
    idx=$((idx + 1))

    if [[ ! -f "$wf_path" ]]; then
      fail "$cid" "$cat" "Missing release workflow for SLSA provenance check: ${wf_rel}"
      continue
    fi

    if err_out="$(audit_slsa_provenance_wiring "$wf_path")"; then
      pass "$cid" "$cat" "${wf_rel} wires isolated SLSA provenance attestation job (id-token: write, attestations: write, contents: read, gated on release creation)"
    else
      local joined
      joined="$(printf '%s' "$err_out" | tr '\n' '; ' | sed 's/;[[:space:]]*$//')"
      fail "$cid" "$cat" "${wf_rel} SLSA provenance wiring failed: ${joined}"
    fi
  done

  # 8.3: SECURITY.md Verification Guide & Safe Expunging Process
  local sec_md=""
  if [[ -f "${TARGET_DIR}/.github/SECURITY.md" ]]; then
    sec_md="${TARGET_DIR}/.github/SECURITY.md"
  elif [[ -f "${TARGET_DIR}/SECURITY.md" ]]; then
    sec_md="${TARGET_DIR}/SECURITY.md"
  fi

  if [[ -z "$sec_md" ]]; then
    fail "8.3" "$cat" "Missing .github/SECURITY.md (or SECURITY.md)"
  else
    local sec_errs=()
    grep -Fq 'gh attestation verify' "$sec_md" || sec_errs+=("missing 'gh attestation verify' verification instructions")
    grep -Eqi 'safe[[:space:]]+expung|expunging[[:space:]]+process' "$sec_md" || sec_errs+=("missing documented Safe Expunging Process (SLSA v1.2 Source L2)")

    if [[ "${#sec_errs[@]}" -eq 0 ]]; then
      pass "8.3" "$cat" "${sec_md#"${TARGET_DIR}/"} documents 'gh attestation verify' and Safe Expunging Process"
    else
      local joined
      joined="$(IFS='; '; printf '%s' "${sec_errs[*]}")"
      fail "8.3" "$cat" "${sec_md#"${TARGET_DIR}/"} incomplete: ${joined}"
    fi
  fi
}

# ---------------------------------------------------------------------------
# Main Execution
# ---------------------------------------------------------------------------
main() {
  if [[ "$JSON_MODE" -eq 0 ]]; then
    printf '=== Security Audit (%s mode): %s ===\n' \
      "$([[ "$OFFLINE" -eq 1 ]] && echo "offline" || echo "online")" "$TARGET_DIR"
  fi

  collect_workflows

  check_1_topology
  check_2_codeowners
  check_3_source_gate_and_rulesets
  check_4_release_please
  check_5_sha_pinning
  check_6_security_lab
  check_7_actions_and_environments
  check_8_slsa_and_security_md

  local overall_status="PASS"
  if [[ "$FAIL_COUNT" -gt 0 ]]; then
    overall_status="FAIL"
  fi

  if [[ "$JSON_MODE" -eq 1 ]]; then
    local checks_json="[]" i
    for ((i = 0; i < ${#RES_IDS[@]}; i++)); do
      checks_json="$(printf '%s' "$checks_json" | jq -c \
        --arg id "${RES_IDS[$i]}" \
        --arg cat "${RES_CATS[$i]}" \
        --arg st "${RES_STATS[$i]}" \
        --arg msg "${RES_MSGS[$i]}" \
        '. + [{id: $id, category: $cat, status: $st, message: $msg}]')"
    done
    jq -n \
      --arg dir "$TARGET_DIR" \
      --arg mode "$([[ "$OFFLINE" -eq 1 ]] && echo "offline" || echo "online")" \
      --arg owner "$OWNER" \
      --arg repo "$REPO" \
      --arg status "$overall_status" \
      --argjson pass "$PASS_COUNT" \
      --argjson fail "$FAIL_COUNT" \
      --argjson warn "$WARN_COUNT" \
      --argjson checks "$checks_json" \
      '{
        directory: $dir,
        mode: $mode,
        owner: (if $owner == "" then null else $owner end),
        repo: (if $repo == "" then null else $repo end),
        summary: {
          status: $status,
          pass: $pass,
          fail: $fail,
          warn: $warn
        },
        checks: $checks
      }'
  else
    printf -- '---\nSummary: %s (PASS=%d, FAIL=%d, WARN=%d)\n' \
      "$overall_status" "$PASS_COUNT" "$FAIL_COUNT" "$WARN_COUNT"
  fi

  if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
  fi
  exit 0
}

main
