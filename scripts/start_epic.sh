#!/usr/bin/env bash
# Cut a new feature, fix, or epic branch strictly from freshly synced 'devel' HEAD.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: start_epic.sh <name> [--prefix epic|feat|fix] [--dir PATH] [--no-sync]

Arguments:
  <name>                   Human-readable branch name (sanitized into strict kebab-case)

Options:
  --prefix epic|feat|fix   Branch prefix (default: epic)
  --dir PATH               Target repository directory (default: .)
  --no-sync                Skip running sync_upstream.sh before cutting the branch
  -h, --help               Show this help message
EOF
}

main() {
  local raw_name=""
  local prefix="epic"
  local target_dir="."
  local no_sync="false"

  while (( $# > 0 )); do
    case "$1" in
      --prefix)
        (( $# >= 2 )) || die "--prefix requires one of: epic, feat, fix."
        prefix="$2"
        shift 2
        ;;
      --dir)
        (( $# >= 2 )) || die "--dir requires a path argument."
        target_dir="$2"
        shift 2
        ;;
      --no-sync)
        no_sync="true"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --)
        shift
        if (( $# > 0 )) && [[ -z "$raw_name" ]]; then
          raw_name="$*"
          break
        fi
        die "Unexpected positional arguments: $*"
        ;;
      -*)
        die "Unknown option: $1 (run with --help for usage)"
        ;;
      *)
        if [[ -z "$raw_name" ]]; then
          raw_name="$1"
        else
          raw_name="${raw_name} $1"
        fi
        shift
        ;;
    esac
  done

  if [[ -z "$raw_name" ]]; then
    usage >&2
    die "Missing required <name> argument."
  fi

  case "$prefix" in
    epic|feat|fix) ;;
    *) die "Invalid --prefix '${prefix}'. Allowed values: epic, feat, fix." ;;
  esac

  require_cmd git
  [[ -d "$target_dir" ]] || die "Target directory does not exist: ${target_dir}"
  local abs_dir
  abs_dir="$(cd "$target_dir" && pwd)"

  local slug=""
  if ! slug="$(sanitize_slug "$raw_name")"; then
    die "Branch name '${raw_name}' sanitized to an empty slug. Include alphanumeric characters."
  fi

  local branch_name="${prefix}/${slug}"

  if [[ "$no_sync" != "true" ]]; then
    log_info "Synchronizing upstream branches before cutting '${branch_name}'..."
    "${SCRIPT_DIR}/sync_upstream.sh" --dir "$abs_dir"
  else
    if ! git -C "$abs_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      die "Directory is not a Git repository: ${abs_dir}"
    fi
  fi

  if ! git -C "$abs_dir" show-ref --verify --quiet refs/heads/devel; then
    die "Local 'devel' branch not found in '${abs_dir}'. Initialize or fetch 'devel' first."
  fi

  if git -C "$abs_dir" show-ref --verify --quiet "refs/heads/${branch_name}"; then
    die "Branch '${branch_name}' already exists in '${abs_dir}'."
  fi

  local devel_sha
  devel_sha="$(git -C "$abs_dir" rev-parse --short devel)"
  log_info "Creating branch '${branch_name}' strictly from devel (${devel_sha})..."
  git -C "$abs_dir" switch -c "$branch_name" devel >/dev/null

  log_info "Switched to new branch '${branch_name}' off devel (${devel_sha})."
  log_info "Use Conventional Commits (feat:, fix:, chore:) and open your PR targeting 'devel'."
}

main "$@"
