#!/usr/bin/env bash
# ==============================================================================
# Vaultwarden Serverless Container Build Script
# Builds Vaultwarden from source with native S3 storage (Apache OpenDAL: sqlite,s3),
# Litestream replication, and the static Go Supervisor via Docker Buildx.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOCKERFILE="${SCRIPT_DIR}/Dockerfile"

# --- Logging helpers ---
log_info()  { printf '[INFO]  %s\n' "$*"; }
log_warn()  { printf '[WARN]  %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

# --- Read pinned defaults from Dockerfile so defaults stay single-source-of-truth ---
dockerfile_arg() {
  local key="$1"
  local fallback="$2"
  local val=""
  if [[ -f "${DOCKERFILE}" ]]; then
    val="$(sed -n "s/^ARG ${key}=//p" "${DOCKERFILE}" | head -n 1 | tr -d '\r')"
  fi
  printf '%s' "${val:-${fallback}}"
}

PINNED_VW_VERSION="$(dockerfile_arg VAULTWARDEN_VERSION "1.37.5")"
PINNED_VW_FEATURES="$(dockerfile_arg VAULTWARDEN_FEATURES "sqlite,s3")"
PINNED_LS_VERSION="$(dockerfile_arg LITESTREAM_VERSION "0.5.18")"
PINNED_GO_VERSION="$(dockerfile_arg GO_VERSION "1.27.4")"
PINNED_RUST_VERSION="$(dockerfile_arg RUST_VERSION "1.99.1")"
PINNED_DEBIAN_VERSION="$(dockerfile_arg DEBIAN_VERSION "trixie")"
PINNED_XX_VERSION="$(dockerfile_arg XX_VERSION "1.10.0")"
PINNED_WEB_VAULT_DIGEST="$(dockerfile_arg WEB_VAULT_DIGEST "sha256:7baaa7d5349742548b6c44e557c1512157b22010cdf314ccc399ffdcacb5eb52")"

# --- Runtime defaults (overridable via env or CLI flags) ---
IMAGE="${IMAGE:-vaultwarden-serverless}"
TAGS=()
if [[ -n "${IMAGE_TAG:-}" ]]; then
  TAGS+=("${IMAGE_TAG}")
fi

VAULTWARDEN_VERSION="${VAULTWARDEN_VERSION:-${PINNED_VW_VERSION}}"
VAULTWARDEN_FEATURES="${VAULTWARDEN_FEATURES:-${PINNED_VW_FEATURES}}"
LITESTREAM_VERSION="${LITESTREAM_VERSION:-${PINNED_LS_VERSION}}"
GO_VERSION="${GO_VERSION:-${PINNED_GO_VERSION}}"
RUST_VERSION="${RUST_VERSION:-${PINNED_RUST_VERSION}}"
DEBIAN_VERSION="${DEBIAN_VERSION:-${PINNED_DEBIAN_VERSION}}"
XX_VERSION="${XX_VERSION:-${PINNED_XX_VERSION}}"
WEB_VAULT_DIGEST="${WEB_VAULT_DIGEST:-${PINNED_WEB_VAULT_DIGEST}}"

PLATFORMS="${PLATFORMS:-}"
PUSH=false
LOAD=false
NO_CACHE=false
USE_LATEST=false
SKIP_TESTS=false
TEST_ONLY=false
CHECK_VERSIONS=false
DRY_RUN=false
EXPLICIT_RUST_VERSION=false
EXPLICIT_VW_VERSION=false
EXPLICIT_WEB_VAULT_DIGEST=false
BUILDER_NAME="${BUILDX_BUILDER:-vw-serverless-builder}"

usage() {
  cat <<EOF
Usage: ./build.sh [OPTIONS]

Build the vaultwarden-serverless container image with Vaultwarden compiled from
source with native S3 storage (Apache OpenDAL, features: ${PINNED_VW_FEATURES}).

Options:
  --image <name>               Image name/repository (default: ${IMAGE})
  --tag <tag>                  Image tag; repeatable (default: latest)
  --platform <list>            Target platform(s), e.g. linux/amd64 or linux/amd64,linux/arm64
                               (default: host arch for --load, linux/amd64,linux/arm64 for --push)
  --push                       Push multi-arch image to registry via buildx
  --load                       Load single-arch image into local Docker daemon (default)
  --latest                     Resolve latest upstream Vaultwarden, Rust, Litestream, and Go versions
  --check-versions             Compare pinned Dockerfile versions against latest upstream releases and exit
  --vw-version <ver>           Vaultwarden git tag/version (default: ${PINNED_VW_VERSION})
  --vw-features <features>     Vaultwarden Cargo features (default: ${PINNED_VW_FEATURES})
  --litestream-version <ver>   Litestream version (default: ${PINNED_LS_VERSION})
  --go-version <ver>           Go toolchain version (default: ${PINNED_GO_VERSION})
  --rust-version <ver>         Rust toolchain version (default: ${PINNED_RUST_VERSION})
  --web-vault-digest <digest>  Immutable vaultwarden/web-vault sha256 digest
  --debian-version <codename>  Debian base codename (default: ${PINNED_DEBIAN_VERSION})
  --xx-version <ver>           tonistiigi/xx cross-compile helper version (default: ${PINNED_XX_VERSION})
  --no-cache                   Disable Docker build cache
  --skip-tests                 Skip unit tests before Docker build
  --test-only                  Run Go/Python unit tests & static cross-compile checks only (no Docker)
  --dry-run                    Print resolved build configuration and docker command without running
  -h, --help                   Show this help message

Examples:
  ./build.sh                                             # Test + build local host-arch image
  ./build.sh --latest --image ghcr.io/user/vw --push     # Resolve latest upstream & push multi-arch
  ./build.sh --check-versions                            # Check for upstream component updates
  ./build.sh --test-only                                 # Run tests & static Go binary checks only
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --image)
      IMAGE="$2"; shift 2 ;;
    --tag)
      TAGS+=("$2"); shift 2 ;;
    --platform)
      PLATFORMS="$2"; shift 2 ;;
    --push)
      PUSH=true; shift ;;
    --load)
      LOAD=true; shift ;;
    --latest)
      USE_LATEST=true; shift ;;
    --check-versions)
      CHECK_VERSIONS=true; shift ;;
    --vw-version)
      VAULTWARDEN_VERSION="${2#v}"; EXPLICIT_VW_VERSION=true; shift 2 ;;
    --vw-features)
      VAULTWARDEN_FEATURES="$2"; shift 2 ;;
    --litestream-version)
      LITESTREAM_VERSION="${2#v}"; shift 2 ;;
    --go-version)
      GO_VERSION="${2#go}"; shift 2 ;;
    --rust-version)
      RUST_VERSION="$2"; EXPLICIT_RUST_VERSION=true; shift 2 ;;
    --web-vault-digest)
      WEB_VAULT_DIGEST="$2"; EXPLICIT_WEB_VAULT_DIGEST=true; shift 2 ;;
    --debian-version)
      DEBIAN_VERSION="$2"; shift 2 ;;
    --xx-version)
      XX_VERSION="$2"; shift 2 ;;
    --no-cache)
      NO_CACHE=true; shift ;;
    --skip-tests)
      SKIP_TESTS=true; shift ;;
    --test-only)
      TEST_ONLY=true; shift ;;
    --dry-run)
      DRY_RUN=true; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      log_error "Unknown option: $1"
      usage >&2
      exit 1 ;;
  esac
done

if [[ ${#TAGS[@]} -eq 0 ]]; then
  TAGS=("latest")
fi

if [[ "${PUSH}" == "true" && "${LOAD}" == "true" ]]; then
  log_error "--push and --load cannot be used together."
  exit 1
fi

if [[ "${PUSH}" == "false" && "${LOAD}" == "false" ]]; then
  LOAD=true
fi

# --- Upstream version resolution helpers ---
github_curl() {
  local url="$1"
  if [[ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ]]; then
    curl -fsSL -H "Authorization: Bearer ${GH_TOKEN:-${GITHUB_TOKEN}}" -H "Accept: application/vnd.github+json" "${url}"
  else
    curl -fsSL -H "Accept: application/vnd.github+json" "${url}"
  fi
}

json_extract() {
  local expr="$1"
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "import sys,json; data=json.load(sys.stdin); print(${expr})"
  elif command -v jq >/dev/null 2>&1; then
    case "${expr}" in
      "data.get('tag_name','')") jq -r '.tag_name // ""' ;;
      "data[0].get('version','')") jq -r '.[0].version // ""' ;;
      *) log_error "Unsupported JSON expression without python3: ${expr}"; return 1 ;;
    esac
  else
    log_error "Either python3 or jq is required to query upstream versions."
    return 1
  fi
}

fetch_latest_vw_version() {
  local tag
  tag="$(github_curl "https://api.github.com/repos/dani-garcia/vaultwarden/releases/latest" | json_extract "data.get('tag_name','')")"
  printf '%s' "${tag#v}"
}

fetch_vw_rust_version() {
  local vw_ver="$1"
  local toml
  toml="$(curl -fsSL "https://raw.githubusercontent.com/dani-garcia/vaultwarden/${vw_ver}/rust-toolchain.toml" 2>/dev/null || true)"
  printf '%s' "${toml}" | sed -n 's/^channel[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
}

fetch_vw_web_vault_digest() {
  local vw_ver="$1"
  local yaml
  yaml="$(curl -fsSL "https://raw.githubusercontent.com/dani-garcia/vaultwarden/${vw_ver}/docker/DockerSettings.yaml" 2>/dev/null || true)"
  printf '%s' "${yaml}" | sed -n 's/^vault_image_digest:[[:space:]]*"\{0,1\}\(sha256:[0-9a-fA-F]*\)"\{0,1\}.*/\1/p' | head -n 1
}

fetch_latest_litestream_version() {
  local tag
  tag="$(github_curl "https://api.github.com/repos/benbjohnson/litestream/releases/latest" | json_extract "data.get('tag_name','')")"
  printf '%s' "${tag#v}"
}

fetch_latest_go_version() {
  local ver
  ver="$(curl -fsSL "https://go.dev/dl/?mode=json" | json_extract "data[0].get('version','')")"
  printf '%s' "${ver#go}"
}

host_linux_platform() {
  local arch
  arch="$(uname -m)"
  case "${arch}" in
    x86_64|amd64)  printf 'linux/amd64' ;;
    arm64|aarch64) printf 'linux/arm64' ;;
    *)             printf 'linux/amd64' ;;
  esac
}

# --- Handle --check-versions ---
if [[ "${CHECK_VERSIONS}" == "true" ]]; then
  log_info "Checking latest upstream component versions..."
  LATEST_VW="$(fetch_latest_vw_version)"
  LATEST_RUST="$(fetch_vw_rust_version "${LATEST_VW:-${PINNED_VW_VERSION}}")"
  LATEST_WEB_VAULT="$(fetch_vw_web_vault_digest "${LATEST_VW:-${PINNED_VW_VERSION}}")"
  LATEST_LS="$(fetch_latest_litestream_version)"
  LATEST_GO="$(fetch_latest_go_version)"

  printf '\n%-18s %-22s %-22s %s\n' "COMPONENT" "PINNED" "LATEST" "STATUS"
  printf '%-18s %-22s %-22s %s\n' "---------" "------" "------" "------"
  print_row() {
    local name="$1" pinned="$2" latest="$3"
    local status="up-to-date"
    if [[ -n "${latest}" && "${pinned}" != "${latest}" ]]; then
      status="update available"
    fi
    printf '%-18s %-22s %-22s %s\n' "${name}" "${pinned}" "${latest:-unknown}" "${status}"
  }
  print_row "Vaultwarden" "${PINNED_VW_VERSION}" "${LATEST_VW}"
  print_row "Web Vault" "${PINNED_WEB_VAULT_DIGEST:0:19}..." "${LATEST_WEB_VAULT:+${LATEST_WEB_VAULT:0:19}...}"
  print_row "Rust (VW)" "${PINNED_RUST_VERSION}" "${LATEST_RUST}"
  print_row "Litestream" "${PINNED_LS_VERSION}" "${LATEST_LS}"
  print_row "Go" "${PINNED_GO_VERSION}" "${LATEST_GO}"
  printf '\n'
  exit 0
fi

# --- Resolve latest upstream versions when --latest is requested ---
if [[ "${USE_LATEST}" == "true" ]]; then
  log_info "Resolving latest upstream versions..."
  if [[ "${EXPLICIT_VW_VERSION}" == "false" ]]; then
    resolved_vw="$(fetch_latest_vw_version)"
    if [[ -n "${resolved_vw}" ]]; then
      VAULTWARDEN_VERSION="${resolved_vw}"
    else
      log_warn "Failed to resolve latest Vaultwarden version; keeping ${VAULTWARDEN_VERSION}"
    fi
  fi
  if [[ "${EXPLICIT_RUST_VERSION}" == "false" ]]; then
    resolved_rust="$(fetch_vw_rust_version "${VAULTWARDEN_VERSION}")"
    if [[ -n "${resolved_rust}" ]]; then
      RUST_VERSION="${resolved_rust}"
    else
      log_warn "Failed to resolve Rust toolchain for Vaultwarden ${VAULTWARDEN_VERSION}; keeping ${RUST_VERSION}"
    fi
  fi
  if [[ "${EXPLICIT_WEB_VAULT_DIGEST}" == "false" ]]; then
    resolved_wv="$(fetch_vw_web_vault_digest "${VAULTWARDEN_VERSION}")"
    if [[ -n "${resolved_wv}" ]]; then
      WEB_VAULT_DIGEST="${resolved_wv}"
    else
      log_warn "Failed to resolve web-vault digest for Vaultwarden ${VAULTWARDEN_VERSION}; keeping ${WEB_VAULT_DIGEST}"
    fi
  fi
  resolved_ls="$(fetch_latest_litestream_version)"
  if [[ -n "${resolved_ls}" ]]; then
    LITESTREAM_VERSION="${resolved_ls}"
  else
    log_warn "Failed to resolve latest Litestream version; keeping ${LITESTREAM_VERSION}"
  fi
  resolved_go="$(fetch_latest_go_version)"
  if [[ -n "${resolved_go}" ]]; then
    GO_VERSION="${resolved_go}"
  else
    log_warn "Failed to resolve latest Go version; keeping ${GO_VERSION}"
  fi
elif [[ "${EXPLICIT_VW_VERSION}" == "true" ]]; then
  if [[ "${EXPLICIT_RUST_VERSION}" == "false" ]]; then
    resolved_rust="$(fetch_vw_rust_version "${VAULTWARDEN_VERSION}")"
    if [[ -n "${resolved_rust}" ]]; then
      RUST_VERSION="${resolved_rust}"
    fi
  fi
  if [[ "${EXPLICIT_WEB_VAULT_DIGEST}" == "false" ]]; then
    resolved_wv="$(fetch_vw_web_vault_digest "${VAULTWARDEN_VERSION}")"
    if [[ -n "${resolved_wv}" ]]; then
      WEB_VAULT_DIGEST="${resolved_wv}"
    fi
  fi
fi

# --- Default platforms based on --push vs --load ---
if [[ -z "${PLATFORMS}" ]]; then
  if [[ "${PUSH}" == "true" ]]; then
    PLATFORMS="linux/amd64,linux/arm64"
  else
    PLATFORMS="$(host_linux_platform)"
  fi
fi

if [[ "${LOAD}" == "true" && "${PLATFORMS}" == *,* ]]; then
  log_error "Docker Buildx --load supports only a single platform (got: ${PLATFORMS})."
  log_error "Use --push for multi-arch images, or pass a single --platform (e.g. --platform $(host_linux_platform))."
  exit 1
fi

# --- Run unit tests & static compilation checks ---
run_tests() {
  log_info "Running Go Supervisor unit tests (with race detector)..."
  (cd "${SCRIPT_DIR}" && go test -race -v ./...)

  if [[ -d "${SCRIPT_DIR}/.github/scripts" ]] && command -v python3 >/dev/null 2>&1; then
    log_info "Running release automation Python unit tests..."
    (cd "${SCRIPT_DIR}" && python3 -m unittest discover -s .github/scripts -p "test_*.py" -v)
  fi

  log_info "Checking shell script syntax..."
  bash -n "${SCRIPT_DIR}/build.sh"
  if [[ -f "${SCRIPT_DIR}/deploy.example.sh" ]]; then
    bash -n "${SCRIPT_DIR}/deploy.example.sh"
  fi
}

verify_static_go_build() {
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "${tmp_dir}"' RETURN

  log_info "Verifying CGO-free static Go Supervisor cross-compilation (linux/amd64, linux/arm64)..."
  (
    cd "${SCRIPT_DIR}"
    CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -ldflags="-s -w" -o "${tmp_dir}/supervisor-amd64" ./cmd/supervisor
    CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -ldflags="-s -w" -o "${tmp_dir}/supervisor-arm64" ./cmd/supervisor
  )

  if command -v file >/dev/null 2>&1; then
    file "${tmp_dir}/supervisor-amd64" | grep -q "statically linked" || {
      log_error "amd64 binary is not statically linked"
      return 1
    }
    file "${tmp_dir}/supervisor-arm64" | grep -q "statically linked" || {
      log_error "arm64 binary is not statically linked"
      return 1
    }
  fi
  log_info "Static Go cross-compilation verified cleanly."
}

if [[ "${TEST_ONLY}" == "true" ]]; then
  run_tests
  verify_static_go_build
  log_info "All tests and static compilation checks passed."
  exit 0
fi

if [[ "${SKIP_TESTS}" == "false" ]]; then
  run_tests
fi

# --- Resolve git metadata for OCI labels ---
GIT_SHA="$(git -C "${SCRIPT_DIR}" rev-parse --short=12 HEAD 2>/dev/null || printf 'unknown')"
BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

log_info "Build Configuration:"
log_info "  Image:        ${IMAGE} (tags: ${TAGS[*]})"
log_info "  Platforms:    ${PLATFORMS}"
log_info "  Output mode:  $(if [[ "${PUSH}" == "true" ]]; then printf 'push'; else printf 'load'; fi)"
log_info "  Vaultwarden:  v${VAULTWARDEN_VERSION} (features: ${VAULTWARDEN_FEATURES})"
log_info "  Web Vault:    ${WEB_VAULT_DIGEST}"
log_info "  Litestream:   v${LITESTREAM_VERSION}"
log_info "  Go Toolchain: ${GO_VERSION}"
log_info "  Rust (VW):    ${RUST_VERSION}"
log_info "  Base OS:      debian:${DEBIAN_VERSION}-slim"
log_info "  Git Revision: ${GIT_SHA}"

# --- Assemble docker buildx command ---
BUILD_CMD=(
  docker buildx build
  --file "${DOCKERFILE}"
  --platform "${PLATFORMS}"
  --build-arg "VAULTWARDEN_VERSION=${VAULTWARDEN_VERSION}"
  --build-arg "VAULTWARDEN_FEATURES=${VAULTWARDEN_FEATURES}"
  --build-arg "LITESTREAM_VERSION=${LITESTREAM_VERSION}"
  --build-arg "GO_VERSION=${GO_VERSION}"
  --build-arg "RUST_VERSION=${RUST_VERSION}"
  --build-arg "DEBIAN_VERSION=${DEBIAN_VERSION}"
  --build-arg "XX_VERSION=${XX_VERSION}"
  --build-arg "WEB_VAULT_DIGEST=${WEB_VAULT_DIGEST}"
  --label "org.opencontainers.image.title=vaultwarden-serverless"
  --label "org.opencontainers.image.description=Serverless Vaultwarden with native S3 storage (OpenDAL) and Litestream SQLite replication"
  --label "org.opencontainers.image.created=${BUILD_DATE}"
  --label "org.opencontainers.image.revision=${GIT_SHA}"
  --label "org.opencontainers.image.version=${VAULTWARDEN_VERSION}"
  --label "org.vaultwarden-serverless.vaultwarden.version=${VAULTWARDEN_VERSION}"
  --label "org.vaultwarden-serverless.vaultwarden.features=${VAULTWARDEN_FEATURES}"
  --label "org.vaultwarden-serverless.litestream.version=${LITESTREAM_VERSION}"
  --label "org.vaultwarden-serverless.go.version=${GO_VERSION}"
  --label "org.vaultwarden-serverless.rust.version=${RUST_VERSION}"
)

for tag in "${TAGS[@]}"; do
  BUILD_CMD+=(--tag "${IMAGE}:${tag}")
done

if [[ "${NO_CACHE}" == "true" ]]; then
  BUILD_CMD+=(--no-cache)
fi

if [[ "${PUSH}" == "true" ]]; then
  BUILD_CMD+=(--push)
else
  BUILD_CMD+=(--load)
fi

BUILD_CMD+=("${SCRIPT_DIR}")

if [[ "${DRY_RUN}" == "true" ]]; then
  log_info "Dry run — command that would be executed:"
  printf '  '
  printf '%q ' "${BUILD_CMD[@]}"
  printf '\n'
  exit 0
fi

# --- Verify Docker & Buildx availability ---
if ! command -v docker >/dev/null 2>&1; then
  log_error "docker CLI not found in PATH. Install Docker / OrbStack / Colima or run with --test-only."
  exit 1
fi

if ! docker buildx version >/dev/null 2>&1; then
  log_error "docker buildx plugin is required for multi-stage/BuildKit builds."
  exit 1
fi

# Ensure a docker-container buildx builder is available for multi-arch builds
if [[ "${PLATFORMS}" == *,* ]]; then
  if ! docker buildx inspect "${BUILDER_NAME}" >/dev/null 2>&1; then
    log_info "Creating Buildx builder '${BUILDER_NAME}' (docker-container driver) for multi-platform build..."
    docker buildx create --name "${BUILDER_NAME}" --driver docker-container --bootstrap >/dev/null
  fi
  BUILD_CMD=(docker buildx build --builder "${BUILDER_NAME}" "${BUILD_CMD[@]:3}")
fi

log_info "Starting Docker Buildx build..."
"${BUILD_CMD[@]}"
log_info "Container image build completed successfully: ${IMAGE}:${TAGS[0]}"
