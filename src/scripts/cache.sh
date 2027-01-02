step_log() {
  message=$1
  printf "\n\033[90;1m==> \033[0m\033[37;1m%s\033[0m\n" "$message"
}

add_log() {
  mark=$1
  shift
  subjects=("$@")
  for subject in "${subjects[@]}"; do
    if [ "$mark" = "$tick" ]; then
      printf "\033[32;1m%s \033[0m\033[34;1m%s \033[0m\033[90;1m%s\033[0m\n" "$mark" "$subject" "Added $subject"
    else
      printf "\033[31;1m%s \033[0m\033[34;1m%s \033[0m\033[90;1m%s\033[0m\n" "$mark" "$subject" "Failed to setup $subject"
      [ "${fail_fast:?}" = "true" ] && exit 1
    fi
  done
}

get_api_version_from_repo() {
  local php_header="https://raw.githubusercontent.com/php/php-src/PHP-$version/main/php.h"
  local header="${RUNNER_TEMP:?}/php.h" status_code
  status_code=$(curl -sSL -o "$header" -w "%{http_code}" "$php_header") || return 1
  if [ "$status_code" = 404 ]; then
    curl -fsSL --retry 5 -o "$header" "${php_header/PHP-$version/master}" || return 1
  elif [ "$status_code" != 200 ]; then
    return 1
  fi
  awk '$1 == "#define" && $2 == "PHP_API_VERSION" { print $3; exit }' "$header"
}

get_api_version() {
  case $version in
  5.3) echo "20090626" ;;
  5.4) echo "20100525" ;;
  5.5) echo "20121212" ;;
  5.6) echo "20131226" ;;
  7.0) echo "20151012" ;;
  7.1) echo "20160303" ;;
  7.2) echo "20170718" ;;
  7.3) echo "20180731" ;;
  7.4) echo "20190902" ;;
  8.0) echo "20200930" ;;
  8.1) echo "20210902" ;;
  8.2) echo "20220829" ;;
  8.3) echo "20230831" ;;
  8.4) echo "20240924" ;;
  8.5) echo "20250925" ;;
  *) get_api_version_from_repo ;;
  esac
}

fix_ownership() {
  sudo chown -R "$USER":"$(id -g -n)" "${1:?}"
}

wait_for_jobs() {
  local pid status=0
  for pid in "$@"; do
    wait "$pid" || status=1
  done
  return "$status"
}

add_config() {
  dependent_extension=$1
  dependency_extension=$2
  echo "$dependency_extension" | sudo tee "${ext_config_directory:?}/$dependent_extension/$dependency_extension" >/dev/null 2>&1
}

extension_dir_darwin() {
  api_version=$1
  if [[ "${version:?}" =~ ${old_versions:?} ]]; then
    echo "/opt/local/lib/php${version/./}/extensions/no-debug-non-zts-$api_version"
  else
    if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" == "1" ]]; then
      echo "/opt/homebrew/lib/php/pecl/$api_version"
    else
      echo "/usr/local/lib/php/pecl/$api_version"
    fi
  fi
}

extension_dir_linux() {
  api_version=$1
  if [[ "${version:?}" =~ ${old_versions:?} ]]; then
    echo "/usr/local/php/$version/lib/php/extensions/no-debug-non-zts-$api_version"
  else
    echo "/usr/lib/php/$api_version"
  fi
}

linux_php_semver() {
  local php_config=/usr/bin/php-config"${version:?}"
  if [ -e "$php_config" ]; then
    grep -Eo 'version="[0-9]+(\.[0-9]+){2}((-?[a-zA-Z]+([0-9]+)?)?){2}' "$php_config" | cut -d '"' -f 2
  fi
}

get_cache_scope() {
  local scope="${GITHUB_REPOSITORY}"
  if [ "${share_cache_across_workflows:-false}" != "true" ]; then
    scope="$scope-${GITHUB_WORKFLOW}"
  fi
  if [ "$runner" = "github" ] && [ "${share_cache_across_jobs:-false}" != "true" ]; then
    scope="$scope-${GITHUB_JOB}"
  fi
  echo "$scope"
}

data() {
  old_versions="5.[3-5]"
  date='20260314'
  arch=$(uname -m)
  if [[ "$os" = Linux || "$os" = Darwin ]]; then
    if ! api_version=$(get_api_version) || [[ ! "$api_version" =~ ^[0-9]{8}$ ]]; then
      echo "Could not determine the PHP $version API version" >&2
      return 1
    fi
    local deps_dir="${RUNNER_TOOL_CACHE:?}/deps/$arch-$api_version"
    sudo install -d -o "$USER" "$deps_dir" || return 1
    printf '%s' "$deps_dir" > "${RUNNER_TEMP:?}/deps-dir" || return 1
  fi
  if [ "$os" = "Linux" ]; then
    . /etc/os-release
    os=$os-$VERSION_CODENAME-$arch
    key="$key$(linux_php_semver)"
    dir=$(extension_dir_linux "$api_version")
    sudo mkdir -p "$dir/deps" && fix_ownership "$dir" || return 1
  elif [ "$os" = "Darwin" ]; then
    os_version=$(sw_vers -productVersion)
    os=$os-$os_version-$arch
    dir=$(extension_dir_darwin "$api_version")
    sudo mkdir -p "$dir/deps" && fix_ownership "$dir" || return 1
    [ "$version" = "8.7" ] && date='20270102'
  else
    os="Windows-$arch"
    dir='C:\\tools\\php\\ext'
    [ "$version" = "8.6" ] && date='20260608'
  fi
  [[ ( -z "$ImageOS" && -z "$ImageVersion" ) ||
     ( -n "$RUNNER_ENVIRONMENT" && "$RUNNER_ENVIRONMENT" = "self-hosted" ) ||
     -n "$ACT" || -n "$CONTAINER" ]] && _runner=self-hosted || _runner=github
  runner="${runner:-${RUNNER:-$_runner}}"
  scope="$(get_cache_scope)"
  if command -v "sha256sum" >/dev/null; then
    key="$(echo -n "$extensions-$key-$scope" | sha256sum | cut -d ' ' -f 1)"
  else
    key="$(echo -n "$extensions-$key-$scope" | openssl dgst -sha256 | cut -d ' ' -f 2)"
  fi
  key="$os"-"$version"-"$key"-"$date"
  echo "$dir" > "${RUNNER_TEMP:?}"/dir
  echo "$key" > "${RUNNER_TEMP:?}"/key
  echo "dir=$dir" >> "${GITHUB_OUTPUT:?}"
  echo "key=$key" >> "${GITHUB_OUTPUT:?}"
}

dependencies() {
  if [ "$os" = "Linux" ] || [ "$os" = "Darwin" ]; then
    export ext_config_directory="/tmp/extcache"
    export deps_cache_directory
    deps_cache_directory=$(cat "${RUNNER_TEMP:?}/deps-dir") || return 1
    setup_dependencies "$extensions" "$(cat "${RUNNER_TEMP:?}"/dir)"
  fi
}

init() {
  export tick="✓"
  export cross="✗"
  script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
  platform_script="$script_dir/$(echo "$os" | tr '[:upper:]' '[:lower:]').sh"
  if [[ "$os" = "Linux" || "$os" = "Darwin" ]]; then
    # shellcheck disable=SC1090
    . "$platform_script"
    self_hosted_helper
  fi
}

run=$1
extensions=$2
version=$3
key=$4
share_cache_across_jobs=${5:-false}
share_cache_across_workflows=${6:-false}
os="$(uname -s)"
init
$run
