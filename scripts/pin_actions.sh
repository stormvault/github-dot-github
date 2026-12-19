#!/usr/bin/env bash
# Deterministic GitHub Actions SHA pinning, linting, updating, and ratchet v0.12.0 installer.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

readonly RATCHET_VERSION="0.12.0"
readonly RATCHET_TAG="v${RATCHET_VERSION}"
readonly RATCHET_SHA512_LINUX_AMD64="0d14cb829d3f5068454402f8198b0d9a29b776c8a070ef3f7e7bbb4f53d16aa15309f8e5042cbb3330b2d415b3c058ef269be946cc267098e2e4ad8a75fa1b5c"
readonly RATCHET_SHA512_LINUX_ARM64="ce5e53eedc7b6f4767a014ec8d4533833c0316cfe09861ca222c38f2bb6a01abee02be027f3c19dc92955908a864851f920b8e59026ebc8fb090bec460ed418f"
readonly RATCHET_SHA512_DARWIN_AMD64="eafc61c49abb0a8599eb56f04b4ca5e9356ffaec18b9d4dfe6dc46190325d40eead50f8cb323f8f15b8e97736aa9e97a0d95085c83b4a1ab1205112afec5666d"
readonly RATCHET_SHA512_DARWIN_ARM64="6088443f3fc09ff86de8fd22c39808dca9379d10c3fb6e16a7a1621aaee3fa5e059b251273fd48b4f977aa470631e8d9df93a4e3a1274347825126374a265660"

_INSTALL_TMPDIR=""
_cleanup_install_tmp() {
  if [[ -n "$_INSTALL_TMPDIR" && -d "$_INSTALL_TMPDIR" ]]; then
    rm -rf "$_INSTALL_TMPDIR"
  fi
}

usage() {
  cat <<'EOF'
Usage: pin_actions.sh [--dir PATH] [--check|--pin|--update|--install] [WORKFLOW_FILE...]

Options:
  --dir PATH    Target repository root directory (default: current directory)
  --check       Lint workflows with 'ratchet lint' and fail on unpinned refs (default)
  --pin         Pin unpinned workflow action/container refs to 40-char commit SHAs
  --update      Update pinned refs within their '# ratchet:' constraints
  --install     Deterministically install sethvargo/ratchet v0.12.0 with SHA-512 verification
  -h, --help    Show this help message
EOF
}

verify_sha512() {
  local expected="$1"
  local filepath="$2"
  local actual=""
  if command -v sha512sum >/dev/null 2>&1; then
    actual="$(sha512sum "$filepath" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 512 "$filepath" | awk '{print $1}')"
  else
    die "Neither 'sha512sum' nor 'shasum' is available to verify ratchet checksum."
  fi
  if [[ "$actual" != "$expected" ]]; then
    die "SHA-512 checksum mismatch for ${filepath}!\n  expected: ${expected}\n  actual:   ${actual}"
  fi
}

install_ratchet() {
  local install_dir="${RATCHET_INSTALL_DIR:-${HOME}/.local/bin}"
  mkdir -p "$install_dir"

  local raw_os raw_arch os arch expected_sha=""
  raw_os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  raw_arch="$(uname -m)"

  case "$raw_os" in
    linux)  os="linux" ;;
    darwin) os="darwin" ;;
    *)      os="" ;;
  esac

  case "$raw_arch" in
    x86_64|amd64)  arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    *)             arch="" ;;
  esac

  if [[ "$os" == "linux" && "$arch" == "amd64" ]]; then
    expected_sha="$RATCHET_SHA512_LINUX_AMD64"
  elif [[ "$os" == "linux" && "$arch" == "arm64" ]]; then
    expected_sha="$RATCHET_SHA512_LINUX_ARM64"
  elif [[ "$os" == "darwin" && "$arch" == "amd64" ]]; then
    expected_sha="$RATCHET_SHA512_DARWIN_AMD64"
  elif [[ "$os" == "darwin" && "$arch" == "arm64" ]]; then
    expected_sha="$RATCHET_SHA512_DARWIN_ARM64"
  fi

  if [[ -n "$expected_sha" ]] && command -v curl >/dev/null 2>&1 && command -v tar >/dev/null 2>&1; then
    trap _cleanup_install_tmp EXIT
    _INSTALL_TMPDIR="$(mktemp -d)"

    local archive="ratchet_${RATCHET_VERSION}_${os}_${arch}.tar.gz"
    local url="https://github.com/sethvargo/ratchet/releases/download/${RATCHET_TAG}/${archive}"

    log_info "Downloading sethvargo/ratchet ${RATCHET_TAG} (${os}/${arch})..."
    if curl -fsSL --retry 3 -o "${_INSTALL_TMPDIR}/${archive}" "$url"; then
      log_info "Verifying SHA-512 checksum..."
      verify_sha512 "$expected_sha" "${_INSTALL_TMPDIR}/${archive}"
      tar -xzf "${_INSTALL_TMPDIR}/${archive}" -C "$_INSTALL_TMPDIR" ratchet
      cp "${_INSTALL_TMPDIR}/ratchet" "${install_dir}/ratchet"
      chmod 0755 "${install_dir}/ratchet"
      log_info "Installed verified ratchet ${RATCHET_TAG} to ${install_dir}/ratchet"
      check_installed_path "$install_dir"
      return 0
    fi
    log_warn "Direct binary download failed; attempting pinned 'go install' fallback..."
  fi

  if command -v go >/dev/null 2>&1; then
    log_info "Installing github.com/sethvargo/ratchet@${RATCHET_TAG} via go install into ${install_dir}..."
    GOBIN="$install_dir" go install "github.com/sethvargo/ratchet@${RATCHET_TAG}"
    chmod 0755 "${install_dir}/ratchet"
    log_info "Installed ratchet ${RATCHET_TAG} to ${install_dir}/ratchet"
    check_installed_path "$install_dir"
    return 0
  fi

  die "Failed to install ratchet ${RATCHET_TAG}: unsupported platform (${raw_os}/${raw_arch}) or missing curl/tar and go."
}

check_installed_path() {
  local install_dir="$1"
  local resolved
  resolved="$(command -v ratchet 2>/dev/null || true)"
  if [[ "$resolved" != "${install_dir}/ratchet" ]]; then
    log_warn "'${install_dir}' is not ahead of '${resolved:-<none>}' in PATH."
    log_warn "Add 'export PATH=\"${install_dir}:\$PATH\"' to your shell profile to prefer the native binary."
  fi
}

export_github_token_if_unset() {
  if [[ -z "${GITHUB_TOKEN:-}" ]] && command -v gh >/dev/null 2>&1; then
    local tok
    tok="$(gh auth token 2>/dev/null || true)"
    if [[ -n "$tok" ]]; then
      export GITHUB_TOKEN="$tok"
    fi
  fi
}

collect_workflow_files() {
  local abs_dir="$1"
  shift
  local -a found=()

  if (( $# > 0 )); then
    local f
    for f in "$@"; do
      if [[ -f "${abs_dir}/${f}" ]]; then
        found+=("$f")
      else
        die "Workflow file not found relative to ${abs_dir}: ${f}"
      fi
    done
  else
    local f
    while IFS= read -r -d '' f; do
      found+=("${f#./}")
    done < <(cd "$abs_dir" && find .github/workflows -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 2>/dev/null | sort -z || true)
  fi

  if (( ${#found[@]} == 0 )); then
    return 1
  fi
  printf '%s\n' "${found[@]}"
}

main() {
  local target_dir="."
  local mode="check"
  local mode_set="false"
  local -a extra_files=()

  while (( $# > 0 )); do
    case "$1" in
      --dir)
        (( $# >= 2 )) || die "--dir requires a path argument."
        target_dir="$2"
        shift 2
        ;;
      --check)
        [[ "$mode_set" == "false" ]] || die "Specify only one of --check, --pin, --update, or --install."
        mode="check"
        mode_set="true"
        shift
        ;;
      --pin)
        [[ "$mode_set" == "false" ]] || die "Specify only one of --check, --pin, --update, or --install."
        mode="pin"
        mode_set="true"
        shift
        ;;
      --update)
        [[ "$mode_set" == "false" ]] || die "Specify only one of --check, --pin, --update, or --install."
        mode="update"
        mode_set="true"
        shift
        ;;
      --install)
        [[ "$mode_set" == "false" ]] || die "Specify only one of --check, --pin, --update, or --install."
        mode="install"
        mode_set="true"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --)
        shift
        while (( $# > 0 )); do
          extra_files+=("$1")
          shift
        done
        ;;
      -*)
        die "Unknown option: $1 (run with --help for usage)"
        ;;
      *)
        extra_files+=("$1")
        shift
        ;;
    esac
  done

  if [[ "$mode" == "install" ]]; then
    install_ratchet
    exit 0
  fi

  [[ -d "$target_dir" ]] || die "Target directory does not exist: ${target_dir}"
  local abs_dir
  abs_dir="$(cd "$target_dir" && pwd)"

  local -a rel_files=()
  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] && rel_files+=("$line")
  done < <(collect_workflow_files "$abs_dir" "${extra_files[@]}" || true)

  if (( ${#rel_files[@]} == 0 )); then
    log_info "No workflow files found under ${abs_dir}/.github/workflows/; nothing to ${mode}."
    exit 0
  fi

  case "$mode" in
    check)
      log_info "Running 'ratchet lint' on ${#rel_files[@]} workflow file(s) in ${abs_dir}..."
      run_ratchet_safe "$abs_dir" lint "${rel_files[@]}"
      log_info "All workflow action references passed 'ratchet lint'."
      ;;
    pin)
      export_github_token_if_unset
      log_info "Running 'ratchet pin' on ${#rel_files[@]} workflow file(s) in ${abs_dir}..."
      run_ratchet_safe "$abs_dir" pin "${rel_files[@]}"
      log_info "Verifying pinned workflows with 'ratchet lint'..."
      run_ratchet_safe "$abs_dir" lint "${rel_files[@]}"
      log_info "Workflow pinning verified."
      ;;
    update)
      export_github_token_if_unset
      log_info "Running 'ratchet update' on ${#rel_files[@]} workflow file(s) in ${abs_dir}..."
      run_ratchet_safe "$abs_dir" update "${rel_files[@]}"
      log_info "Verifying updated workflows with 'ratchet lint'..."
      run_ratchet_safe "$abs_dir" lint "${rel_files[@]}"
      log_info "Workflow update verified."
      ;;
  esac
}

main "$@"
