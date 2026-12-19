#!/usr/bin/env bash
# Mandatory first-operation upstream sync for dual-branch (main <-> devel) repositories.
# Supports conflict-free, force-push-free post-production back-merge + beta manifest sync.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: sync_upstream.sh [OPTIONS]

Options:
  --dir PATH            Target repository directory (default: .)
  --post-release-sync   Create branch 'chore/sync-main-to-devel-<ver>' from devel,
                        cleanly merge origin/main (--no-ff), and sync
                        .release-please-manifest-beta.json to match main's stable version
  --dry-run             Show planned git operations without modifying the repository
  -h, --help            Show this help message
EOF
}

resolve_main_version() {
  local abs_dir="$1"
  local ver=""

  if git -C "$abs_dir" cat-file -e "origin/main:.release-please-manifest.json" 2>/dev/null; then
    ver="$(git -C "$abs_dir" show "origin/main:.release-please-manifest.json" \
      | jq -r '.["."] // empty' 2>/dev/null || true)"
  elif [[ -f "${abs_dir}/.release-please-manifest.json" ]]; then
    ver="$(jq -r '.["."] // empty' "${abs_dir}/.release-please-manifest.json" 2>/dev/null || true)"
  fi

  if [[ -z "$ver" ]]; then
    ver="$(git -C "$abs_dir" describe --tags --abbrev=0 --match 'v[0-9]*' origin/main 2>/dev/null || true)"
  fi

  ver="${ver#v}"
  if [[ -z "$ver" ]]; then
    ver="$(git -C "$abs_dir" rev-parse --short origin/main 2>/dev/null || printf 'latest')"
  fi

  printf '%s\n' "$ver"
}

sync_beta_manifest_file() {
  local abs_dir="$1"
  local stable_ver="$2"
  local beta_manifest="${abs_dir}/.release-please-manifest-beta.json"
  local tmp_file

  tmp_file="$(mktemp "${beta_manifest}.tmp.XXXXXX")"
  if [[ -f "$beta_manifest" ]]; then
    jq --arg v "$stable_ver" '.["."] = $v' "$beta_manifest" >"$tmp_file"
  else
    jq -n --arg v "$stable_ver" '{ ".": $v }' >"$tmp_file"
  fi
  chmod 0644 "$tmp_file"
  mv -f "$tmp_file" "$beta_manifest"
}

main() {
  local target_dir="."
  local post_release_sync="false"
  local dry_run="false"

  while (( $# > 0 )); do
    case "$1" in
      --dir)
        (( $# >= 2 )) || die "--dir requires a path argument."
        target_dir="$2"
        shift 2
        ;;
      --post-release-sync)
        post_release_sync="true"
        shift
        ;;
      --dry-run)
        dry_run="true"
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

  [[ -d "$target_dir" ]] || die "Target directory does not exist: ${target_dir}"
  local abs_dir
  abs_dir="$(cd "$target_dir" && pwd)"

  # 1. Require clean working tree (abort if dirty).
  ensure_clean_worktree "$abs_dir"

  if ! git -C "$abs_dir" remote get-url origin >/dev/null 2>&1; then
    die "No 'origin' remote configured in '${abs_dir}'."
  fi

  if [[ "$dry_run" == "true" ]]; then
    log_info "[DRY-RUN] Working tree in '${abs_dir}' is clean."
    log_info "[DRY-RUN] Note: git reflog is local-only per Git wire protocol and is preserved locally."
    log_info "[DRY-RUN] Would run: git -C '${abs_dir}' fetch --all --prune --tags"
    log_info "[DRY-RUN] Would run: git -C '${abs_dir}' checkout main && git -C '${abs_dir}' pull --ff-only origin main"
    log_info "[DRY-RUN] Would run: git -C '${abs_dir}' checkout devel && git -C '${abs_dir}' pull --ff-only origin devel"
    if [[ "$post_release_sync" == "true" ]]; then
      local preview_ver
      preview_ver="$(resolve_main_version "$abs_dir")"
      local preview_branch="chore/sync-main-to-devel-${preview_ver}"
      log_info "[DRY-RUN] Would create branch '${preview_branch}' from devel"
      log_info "[DRY-RUN] Would merge origin/main into '${preview_branch}' with --no-ff (zero force-push)"
      log_info "[DRY-RUN] Would sync .release-please-manifest-beta.json to v${preview_ver} and commit"
    fi
    exit 0
  fi

  # 2. Fetch all remote refs, prune stale tracking branches, and fetch all tags.
  # Note: git reflog is strictly local-only in Git and is never overwritten by fetch.
  log_info "Fetching all remotes, pruning deleted refs, and syncing tags (local git reflog is preserved)..."
  git -C "$abs_dir" fetch --all --prune --tags

  if ! git -C "$abs_dir" show-ref --verify --quiet refs/remotes/origin/main; then
    die "Remote tracking branch 'origin/main' not found. Push 'main' to origin first."
  fi
  if ! git -C "$abs_dir" show-ref --verify --quiet refs/remotes/origin/devel; then
    die "Remote tracking branch 'origin/devel' not found. Push 'devel' to origin first."
  fi

  # 3. Fast-forward local main to origin/main.
  log_info "Syncing 'main' (--ff-only)..."
  if git -C "$abs_dir" show-ref --verify --quiet refs/heads/main; then
    git -C "$abs_dir" checkout main >/dev/null
    git -C "$abs_dir" pull --ff-only origin main
  else
    git -C "$abs_dir" checkout -b main --track origin/main >/dev/null
  fi

  # 4. Fast-forward local devel to origin/devel.
  log_info "Syncing 'devel' (--ff-only)..."
  if git -C "$abs_dir" show-ref --verify --quiet refs/heads/devel; then
    git -C "$abs_dir" checkout devel >/dev/null
    git -C "$abs_dir" pull --ff-only origin devel
  else
    git -C "$abs_dir" checkout -b devel --track origin/devel >/dev/null
  fi

  # 5. Inspect divergence between main and devel.
  local ahead_main ahead_devel
  ahead_main="$(git -C "$abs_dir" rev-list --count devel..main)"
  ahead_devel="$(git -C "$abs_dir" rev-list --count main..devel)"
  log_info "Branch topology: main is ${ahead_main} commit(s) ahead of devel; devel is ${ahead_devel} commit(s) ahead of main."

  if [[ "$post_release_sync" != "true" ]]; then
    if (( ahead_main > 0 )); then
      log_warn "'main' has ${ahead_main} commit(s) not yet merged into 'devel' (for example, after a production release)."
      log_warn "NEVER force-rebase 'devel' over tagged beta commits (it orphans beta tags and violates SLSA Source immutability)."
      log_warn "Run the clean back-merge + beta manifest sync flow:"
      log_warn "  ${SCRIPT_DIR}/sync_upstream.sh --dir '${abs_dir}' --post-release-sync"
    else
      log_info "Upstream sync complete. Local 'main' and 'devel' are up to date."
    fi
    exit 0
  fi

  # Post-release back-merge sync flow (--post-release-sync).
  local stable_manifest_ver=""
  if git -C "$abs_dir" cat-file -e "origin/main:.release-please-manifest.json" 2>/dev/null; then
    stable_manifest_ver="$(git -C "$abs_dir" show "origin/main:.release-please-manifest.json" \
      | jq -r '.["."] // empty' 2>/dev/null || true)"
  fi
  local current_beta_ver=""
  if [[ -f "${abs_dir}/.release-please-manifest-beta.json" ]]; then
    current_beta_ver="$(jq -r '.["."] // empty' "${abs_dir}/.release-please-manifest-beta.json" 2>/dev/null || true)"
  fi

  if (( ahead_main == 0 )) && [[ -z "$stable_manifest_ver" || "$stable_manifest_ver" == "$current_beta_ver" ]]; then
    log_info "'devel' already contains all commits from 'main' and beta manifest is in sync. Nothing to do."
    exit 0
  fi

  local version version_ref sync_branch
  version="$(resolve_main_version "$abs_dir")"
  version_ref="$(printf '%s' "$version" | tr -cs 'A-Za-z0-9._-' '-' | sed 's/^-//; s/-$//')"
  [[ -n "$version_ref" ]] || version_ref="sync"
  sync_branch="chore/sync-main-to-devel-${version_ref}"

  if git -C "$abs_dir" show-ref --verify --quiet "refs/heads/${sync_branch}"; then
    die "Sync branch '${sync_branch}' already exists locally. Delete or finish it before re-running."
  fi

  log_info "Creating conflict-free back-merge branch '${sync_branch}' from 'devel'..."
  git -C "$abs_dir" switch -c "$sync_branch" devel >/dev/null

  if (( ahead_main > 0 )); then
    log_info "Merging 'origin/main' into '${sync_branch}' with --no-ff (preserving immutable beta tag ancestry)..."
    if ! git -C "$abs_dir" merge --no-ff -m "chore(devel): merge main (v${version}) back into devel" origin/main; then
      die "Merge conflict while merging origin/main into '${sync_branch}'. Resolve conflicts, update .release-please-manifest-beta.json, and commit, or run 'git merge --abort'."
    fi
  fi

  local merged_stable_ver=""
  if [[ -f "${abs_dir}/.release-please-manifest.json" ]]; then
    merged_stable_ver="$(jq -r '.["."] // empty' "${abs_dir}/.release-please-manifest.json" 2>/dev/null || true)"
  fi

  if [[ -n "$merged_stable_ver" ]]; then
    log_info "Syncing .release-please-manifest-beta.json to stable version '${merged_stable_ver}'..."
    sync_beta_manifest_file "$abs_dir" "$merged_stable_ver"
    if [[ -n "$(git -C "$abs_dir" status --porcelain -- .release-please-manifest-beta.json)" ]]; then
      git -C "$abs_dir" add .release-please-manifest-beta.json
      git -C "$abs_dir" commit -m "chore(devel): sync beta manifest to v${merged_stable_ver}" >/dev/null
      log_info "Committed: chore(devel): sync beta manifest to v${merged_stable_ver}"
    else
      log_info ".release-please-manifest-beta.json already matches v${merged_stable_ver}."
    fi
  else
    log_warn ".release-please-manifest.json has no root '.' version entry; skipped beta manifest update."
  fi

  log_info "Post-release sync branch '${sync_branch}' is ready (zero force pushes)."
  log_info "Next steps:"
  log_info "  git -C '${abs_dir}' push -u origin '${sync_branch}'"
  log_info "  gh pr create --base devel --head '${sync_branch}' --title 'chore(devel): sync main (v${version}) back into devel' --body 'Clean post-release back-merge of main into devel with synchronized .release-please-manifest-beta.json.'"
}

main "$@"
