#!/usr/bin/env bash
set -euo pipefail

# Single source of truth for the product version: version.json at the repo root.
# Everything else — project.yml build settings, generated Info.plist literals,
# and the kabe-cli version constant — is synced from it.
#
#   scripts/version.sh show
#   scripts/version.sh check [vX.Y.Z]
#   scripts/version.sh bump <patch|minor|major|X.Y.Z> [--build N]

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION_JSON="${REPO_ROOT}/version.json"
PROJECT_YML="${REPO_ROOT}/project.yml"
CLI_VERSION_SWIFT="${REPO_ROOT}/Sources/kabe-cli/KabeVersion.swift"

fail() { echo "version.sh: $*" >&2; exit 1; }

json_field() {
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" "$VERSION_JSON" | head -1
}

read_version() {
  [[ -f "$VERSION_JSON" ]] || fail "version.json not found at ${VERSION_JSON}"
  VERSION="$(json_field version)"
  BUILD="$(json_field build)"
  [[ -n "$VERSION" ]] || fail "version.json is missing \"version\""
  [[ -n "$BUILD" ]] || fail "version.json is missing \"build\""
}

is_semver() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]
}

# Every project.yml line whose value must equal the expected one; any drift fails.
check_yml_key() {
  local key="$1" expected="$2" actual count=0 drift=0
  while IFS= read -r line; do
    count=$((count + 1))
    actual="$(echo "$line" | sed -E 's/^[^:]*: "(.*)".*/\1/')"
    if [[ "$actual" != "$expected" ]]; then
      echo "DRIFT  project.yml ${key} = ${actual} (expected ${expected})"
      drift=1
    fi
  done < <(grep -E "^[[:space:]]*${key}: \"" "$PROJECT_YML")
  [[ $count -gt 0 ]] || { echo "DRIFT  project.yml has no ${key} entries"; return 1; }
  if [[ $drift -eq 0 ]]; then echo "OK     project.yml ${key} = ${expected} (${count} spots)"; else return 1; fi
}

cmd_show() {
  read_version
  echo "version: ${VERSION}"
  echo "build:   ${BUILD}"
}

cmd_check() {
  local tag="${1:-}"
  read_version
  is_semver "$VERSION" || fail "version.json version '${VERSION}' is not SemVer"
  [[ "$BUILD" =~ ^[0-9]+$ ]] || fail "version.json build '${BUILD}' is not an integer"

  local failed=0
  echo "version.json: ${VERSION} (${BUILD})"

  check_yml_key MARKETING_VERSION "$VERSION" || failed=1
  check_yml_key CURRENT_PROJECT_VERSION "$BUILD" || failed=1
  check_yml_key CFBundleShortVersionString "$VERSION" || failed=1
  check_yml_key CFBundleVersion "$BUILD" || failed=1

  local cli_actual
  cli_actual="$(sed -n 's/.*kabeCLIVersion = "\([^"]*\)".*/\1/p' "$CLI_VERSION_SWIFT" | head -1)"
  if [[ "$cli_actual" == "$VERSION" ]]; then
    echo "OK     kabe-cli KabeVersion.swift = ${VERSION}"
  else
    echo "DRIFT  kabe-cli KabeVersion.swift = ${cli_actual:-<missing>} (expected ${VERSION})"
    failed=1
  fi

  # No other Sources file may pin a product-looking X.Y.Z literal.
  local stray
  while IFS= read -r stray; do
    echo "DRIFT  stray version literal: ${stray}"
    failed=1
  done < <(grep -rnoE '"[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?"' "${REPO_ROOT}/Sources" \
             --include='*.swift' | grep -v 'KabeVersion.swift' || true)

  if [[ -n "$tag" ]]; then
    if [[ "$tag" == "v${VERSION}" ]]; then
      echo "OK     tag ${tag} == v${VERSION}"
    else
      echo "DRIFT  tag ${tag} != v${VERSION} (version.json)"
      failed=1
    fi
  fi

  [[ "$failed" -eq 0 ]] && echo "All version checks passed." || exit 1
}

cmd_bump() {
  local kind="${1:-}" build_arg=""
  [[ -n "$kind" ]] || fail "bump requires <patch|minor|major|X.Y.Z>"
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --build) build_arg="${2:?--build needs a number}"; shift 2 ;;
      *) fail "unknown bump argument: $1" ;;
    esac
  done

  read_version
  local IFS='.' major minor patch new_version
  read -r major minor patch <<<"${VERSION%%-*}"
  case "$kind" in
    patch) new_version="${major}.${minor}.$((patch + 1))" ;;
    minor) new_version="${major}.$((minor + 1)).0" ;;
    major) new_version="$((major + 1)).0.0" ;;
    *)
      is_semver "$kind" || fail "'${kind}' is not patch|minor|major|X.Y.Z"
      new_version="$kind" ;;
  esac

  local new_build
  if [[ -n "$build_arg" ]]; then
    [[ "$build_arg" =~ ^[0-9]+$ ]] || fail "--build must be a positive integer"
    (( build_arg > BUILD )) || fail "--build ${build_arg} is not strictly greater than current build ${BUILD}"
    new_build="$build_arg"
  else
    new_build=$((BUILD + 1))
  fi

  echo "Bumping ${VERSION} (${BUILD}) -> ${new_version} (${new_build})"
  printf '{\n  "version": "%s",\n  "build": %s\n}\n' "$new_version" "$new_build" > "$VERSION_JSON"
  sed -i '' -E \
    -e "s/(MARKETING_VERSION: \")[^\"]+/\1${new_version}/g" \
    -e "s/(CFBundleShortVersionString: \")[^\"]+/\1${new_version}/g" \
    -e "s/(CURRENT_PROJECT_VERSION: \")[^\"]+/\1${new_build}/g" \
    -e "s/(CFBundleVersion: \")[^\"]+/\1${new_build}/g" \
    "$PROJECT_YML"
  sed -i '' -E "s/(kabeCLIVersion = \")[^\"]+/\1${new_version}/" "$CLI_VERSION_SWIFT"

  echo "==> Verifying zero drift"
  cmd_check
}

case "${1:-}" in
  show)  shift; cmd_show "$@" ;;
  check) shift; cmd_check "$@" ;;
  bump)  shift; cmd_bump "$@" ;;
  *) cat >&2 <<'EOF'
usage: scripts/version.sh <command>
  show                    print version and build from version.json
  check [vX.Y.Z]          verify version.json, project.yml, CLI constant (and tag) agree
  bump <patch|minor|major|X.Y.Z> [--build N]
EOF
     exit 2 ;;
esac
