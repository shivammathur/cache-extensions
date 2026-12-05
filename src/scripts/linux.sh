read_env() {
  fail_fast="${fail_fast:-${FAIL_FAST:-false}}"
  [[ -z "${ImageOS}" && -z "${ImageVersion}" || -n ${ACT} ]] && _runner=self-hosted || _runner=github
  runner="${runner:-${RUNNER:-$_runner}}"

  if [[ "$runner" = "github" && $_runner = "self-hosted" ]]; then
    fail_fast=true
    add_log "${cross:?}" "Runner" "Runner set as github in self-hosted environment"
  fi
}

check_package() {
  apt-cache policy "$1" 2>/dev/null | grep -q 'Candidate'
}

add_package() {
  package=$1
  if ! command -v "$package" >/dev/null; then
    check_package "$package" || apt-get update >/dev/null 2>&1
    apt-get install -y "$package" >/dev/null 2>&1 || (apt-get update >/dev/null 2>&1 && apt-get install -y "$package" >/dev/null 2>&1)
  fi
}

add_ppa_package() {
  package=$1
  download_ppa_package "$package" "/tmp/$package.deb" &&
    sudo DEBIAN_FRONTEND=noninteractive dpkg -i "/tmp/$package.deb"
}

link_apt_fast() {
  if ! command -v apt-fast >/dev/null; then
    sudo ln -sf /usr/bin/apt-get /usr/bin/apt-fast
    trap "sudo rm -f /usr/bin/apt-fast 2>/dev/null" exit
  fi
}

download_ppa_file() {
  local file=$1
  local target=$2
  local root
  local available_roots=("https://packages.sury.org/php" "https://ppa.setup-php.com/sury")
  local roots=()
  if [[ -n "${preferred_ppa_root:-}" ]]; then
    roots+=("$preferred_ppa_root")
  fi
  for root in "${available_roots[@]}"; do
    [[ "$root" = "${preferred_ppa_root:-}" ]] && continue
    roots+=("$root")
  done
  rm -f "$target"
  for root in "${roots[@]}"; do
    if curl -H "User-Agent: Debian APT-HTTP/GHA(ce)" --connect-timeout 5 --speed-limit 1 --speed-time 15 -o "$target" -fsL "$root/$file"; then
      preferred_ppa_root=$root
      return 0
    fi
    rm -f "$target"
  done
  return 1
}

fetch_package() {
  if ! [ -e /tmp/Packages ]; then
    . /etc/os-release
    arch=$(dpkg --print-architecture)
    download_ppa_file "dists/$VERSION_CODENAME/main/binary-$arch/Packages.gz" "/tmp/Packages.gz" || return 1
    gzip -df /tmp/Packages.gz
  fi
}

get_dependencies() {
  package=$1
  prefix=$2
  list_deps="$(grep "${package#*-}" "${script_dir:?}"/../lists/linux-deps | cut -d '=' -f 2 | grep -Eo "$prefix.*")"
  IFS=$'\n' read -d '' -r -a package_deps < <(get_package_field "$package" Depends | tr ',' '\n' | grep -E '^\s*'"$prefix" | cut -d '(' -f1 | sed 's/^\s*//;s/\s*$//' | sort -u)
  deps=()
  [[ -n "${list_deps[*]}" ]] && deps+=("${list_deps[@]}")
  [[ -n "${package_deps[*]}" ]] && deps+=("${package_deps[@]}")
  echo "${deps[@]}"
}

get_package_field() {
  awk -v package="$1" -v field="$2:" '
    $1 == "Package:" { found = ($2 == package) }
    found && $1 == field { sub(/^[^:]*:[[:blank:]]*/, ""); print; exit }
  ' /tmp/Packages | tr -d '\r'
}

download_ppa_package() {
  package=$1
  target=$2
  file=$(get_package_field "$package" Filename)
  [[ -n "$file" ]] || return 1
  download_ppa_file "$file" "$target"
}

setup_extensions_helper() (
  dependency_extension=$1
  extension_dir=$2
  cached_extension="${deps_cache_directory:?}/$dependency_extension.so"
  if ! [ -e "$extension_dir/$dependency_extension.so" ]; then
    if ! [ -e "$cached_extension" ]; then
      local staging
      staging=$(mktemp -d "$deps_cache_directory/.download.XXXXXX") || return 1
      trap 'rm -rf "$staging"' EXIT
      download_ppa_package "php${version:?}-$dependency_extension" "$staging/package.deb" || return 1
      sudo dpkg-deb -x "$staging/package.deb" / &&
        sudo cp -p "$extension_dir/$dependency_extension.so" "$staging/extension.so" &&
        mv -f "$staging/extension.so" "$cached_extension" &&
        fix_ownership "$extension_dir"
    else
      sudo cp "$cached_extension" "$extension_dir/"
    fi || {
      sudo rm -f "$extension_dir/$dependency_extension.so"
      return 1
    }
  fi
)

setup_extensions() {
  extension_dir=$1
  IFS=' ' read -r -a dependency_extension_array <<<"$(echo "$2" | xargs -n1 | sort | uniq | xargs)"
  to_wait=()
  step_log "Setup extensions"
  for dependency_extension in "${dependency_extension_array[@]}"; do
    setup_extensions_helper "$dependency_extension" "$extension_dir" &
    to_wait+=($!)
  done
  wait_for_jobs "${to_wait[@]}" || return 1
  add_log "${tick:?}" "${dependency_extension_array[@]}"
}

filter_libraries() {
  libraries="$(echo "$1" | xargs -n1 | sort | uniq | xargs)"
  if [[ "$runner" = "github" && -f "${script_dir:?}/../lists/$VERSION_CODENAME-libs" ]]; then
    for library in $libraries; do
      if grep -i -q -w "$library" "${script_dir:?}"/../lists/"$VERSION_CODENAME"-libs; then
        libraries=${libraries//$library/}
      fi
    done
  fi
  echo "$libraries"
}

setup_libraries() {
  libraries=$1
  if [[ -n "${libraries// /}" ]]; then
    libraries=$(filter_libraries "$libraries")
    if [[ "$libraries" = *libgd* ]]; then
      check_package 'libavif[0-9]*$' && libraries="$libraries libavif[0-9]*$"
      check_package 'libheif[0-9]*$' && libraries="$libraries libheif[0-9]*$"
      check_package 'libraqm[0-9]*$' && libraries="$libraries libraqm[0-9]*$"
      check_package 'libraqm[0-9]*$' && libraries="$libraries libimagequant[0-9]*$"
    fi
    if [[ -n "${libraries// /}" ]]; then
      step_log "Setup libraries"
      IFS=' ' read -r -a libraries_array <<<"$libraries"
      echo "::group::Logs to set up required libraries"
      sudo DEBIAN_FRONTEND=noninteractive apt-fast install --no-install-recommends --no-upgrade -y "${libraries_array[@]}" || (sudo DEBIAN_FRONTEND=noninteractive apt-get update && sudo DEBIAN_FRONTEND=noninteractive apt-fast install --no-install-recommends --no-upgrade -y "${libraries_array[@]}")
      ec="$?"
      if [[ "$libraries" = *libgd* ]]; then add_ppa_package libgd3 || ec=1; fi
      echo "::endgroup::"
      if [ "$ec" -eq "0" ]; then mark="${tick:?}"; else mark="${cross:?}"; fi
      add_log "$mark" "${libraries_array[@]//\[0-9]*$/}"
      return "$ec"
    fi
  fi
}

setup_dependencies() {
  extensions=$1
  extension_dir=$2
  [[ -z "${extensions// }" ]] && return
  IFS=' ' read -r -a extensions_array <<<"$(echo "$extensions" | sed -e "s/pdo[_-]//g" -Ee "s/^|,\s*/ php$version-/g")"
  . /etc/os-release
  sudo rm -rf "${ext_config_directory:?}" || true
  libraries=""
  extension_packages=""
  for extension_package in "${extensions_array[@]}"; do
    [[ ! "$extension_package" =~ php[0-9]+\.[0-9]+-[a-zA-Z0-9]+$ ]] && continue
    fetch_package || return 1
    libraries="$libraries $(get_dependencies "$extension_package" "lib")"
    IFS=' ' read -r -a dependency_extension_packages_array <<<"$(get_dependencies "$extension_package" "php$version-")"
    extension_packages="$extension_packages ${dependency_extension_packages_array[*]}"
    extension_packages="${extension_packages//php$version-common/}"
    for dependency_extension in "${dependency_extension_packages_array[@]}"; do
      if [[ "${dependency_extension#*-}" != 'common' && "$extension_package" != "$dependency_extension"* ]]; then
        mkdir -p "$ext_config_directory/${extension_package#*-}"
        add_config "${extension_package#*-}" "${dependency_extension#*-}"
      fi
    done
  done
  if [[ -n "${libraries// /}" ]]; then
    setup_libraries "$libraries" || return 1
  fi
  if [[ -n "${extension_packages// /}" ]] && [ "${skip_dependency_extensions:=}" != "true" ]; then
    setup_extensions "$extension_dir" "${extension_packages//php$version-/}"
  fi
}

self_hosted_helper() {
  add_package sudo
  add_package curl
  link_apt_fast
  read_env
}
