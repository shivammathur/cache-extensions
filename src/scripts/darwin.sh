fetch_brew_tap() {
  tap=$1
  tap_user=$(dirname "$tap")
  tap_name=$(basename "$tap")
  mkdir -p "$tap_dir/$tap_user"
  curl -sL "https://github.com/$tap/archive/master.tar.gz" | sudo tar -xzf - -C "$tap_dir/$tap_user"
  if [ -d "$tap_dir/$tap_user/$tap_name-master" ]; then
    sudo mv "$tap_dir/$tap_user/$tap_name-master" "$tap_dir/$tap_user/$tap_name"
  fi
}

add_brew_tap() {
  tap=$1
  if ! [ -d "$tap_dir/$tap" ]; then
    if [ "${ImageOS:=}-${ImageVersion:=}" = "-" ]; then
      brew tap --shallow "$tap" >/dev/null 2>&1
    else
      fetch_brew_tap "$tap" >/dev/null 2>&1
      if ! [ -d "$tap_dir/$tap" ]; then
        brew tap --shallow "$tap" >/dev/null 2>&1
      fi
    fi
  fi
  brew trust "$tap" >/dev/null 2>&1
}

get_lookup_extension_name() {
  extension=$1
  case "$extension" in
  http) echo "pecl_http" ;;
  *) echo "$extension" ;;
  esac
}

get_config_extension_name() {
  extension=$1
  case "$extension" in
  http | pecl_http) echo "http" ;;
  phalcon | phalcon3 | phalcon4 | phalcon5) echo "phalcon" ;;
  redis | phpredis) echo "redis" ;;
  xdebug | xdebug2) echo "xdebug" ;;
  *) echo "$extension" ;;
  esac
}

get_formula_name() {
  extension="$(get_lookup_extension_name "$1")"
  case "$extension" in
  redis) echo "phpredis" ;;
  firebird) echo "interbase" ;;
  *) echo "$extension" ;;
  esac
}

get_dependencies() {
  local extension extension_name list_deps formula_name formula_file formula_deps dep deps=()
  extension=$1
  extension_name="$(get_lookup_extension_name "$extension")"
  list_deps="$(grep "^$extension_name=" "${script_dir:?}"/../lists/darwin-deps | cut -d '=' -f 2)"
  formula_name="$(get_formula_name "$extension")"
  formula_file="$tap_dir/$ext_tap/Formula/$formula_name@${version:?}.rb"
  if [ -e "$formula_file" ]; then
    formula_deps=$(awk -F'"' '/^  on_linux do/,/^  end$/ {next}
      /^[[:space:]]*depends_on "[^"]+"([[:space:]]*#.*)?$/ {printf "%s ", $2}' "$formula_file")
  fi
  [[ -n "${list_deps[*]}" ]] && deps+=("${list_deps[@]}")
  [[ -n "${formula_deps[*]}" ]] && deps+=("${formula_deps[@]}")
  for dep in $formula_deps; do
    if [[ $dep == shivammathur/extensions/*@"$version" ]]; then
      dep=${dep##*/}
      deps+=("$(get_dependencies "${dep%@*}")")
    fi
  done
  echo "${deps[@]}"
}

filter_extensions() {
  extensions_array=("$@")
  filtered_extensions=()
  for ext in "${extensions_array[@]}"; do
    extension_name="$(get_lookup_extension_name "$ext")"
    if grep -i -q -w "$extension_name" "${script_dir:?}"/../lists/darwin-extensions ||
      grep -q "^$extension_name=" "${script_dir:?}"/../lists/darwin-deps; then
      filtered_extensions+=("$ext")
    fi
  done
  echo "${filtered_extensions[@]}"
}

extract_portable_extension() {
  local formula=$1 name=$2 bottle sha
  brew fetch "$formula" || return 1
  bottle=$(brew --cache "$formula") || return 1
  sha=$(shasum -a 256 < "$bottle") || return 1
  brew info --json=v2 "$formula" | jq -e --arg sha "${sha%% *}" \
    'any(.formulae[0].bottle.stable.files[]; .sha256 == $sha and .cellar == ":any_skip_relocation")' >/dev/null || return 1
  tar -xOf "$bottle" "${formula##*/}/*/$name.so" > "$3"
}

setup_extensions_helper() (
  dependent_extension=$1
  dependency_extension=$2
  extension_dir=$3
  dependency_extension_name="$(basename "$(echo "$dependency_extension" | cut -d'@' -f 1)")"
  cached_extension="${deps_cache_directory:?}/$dependency_extension_name.so"
  if ! [ -s "$cached_extension" ]; then
    local tmp
    tmp=$(mktemp "$cached_extension.XXXXXX") || return 1
    trap 'rm -f "$tmp"' EXIT
    if brew install --ignore-dependencies "$dependency_extension"; then
      cp "$brew_prefix/opt/${dependency_extension##*/}/$dependency_extension_name.so" "$tmp" || return 1
    else
      extract_portable_extension "$dependency_extension" "$dependency_extension_name" "$tmp" || return 1
    fi
    [ -s "$tmp" ] && chmod 644 "$tmp" && mv -f "$tmp" "$cached_extension" || return 1
  else
    echo "Found $dependency_extension_name extension in cache"
  fi
  sudo install -m 644 "$cached_extension" "$extension_dir/$dependency_extension_name.so" || return 1
  add_config "$dependent_extension" "$dependency_extension_name"
)

setup_extensions() {
  requested_extension=$1
  dependent_extension="$(get_config_extension_name "$requested_extension")"
  extension_dir=$2
  shift 2
  dependency_extensions_array=("$@")
  sudo mkdir -p "$cache_directory"/"$dependent_extension"
  echo "::group::Logs to set up extensions required for $requested_extension"
  for dependency_extension in "${dependency_extensions_array[@]}"; do
    setup_extensions_helper "$dependent_extension" "$dependency_extension" "$extension_dir" || return 1
  done
  echo "::endgroup::"
  add_log "${tick:?}" "${dependency_extensions_array[@]}"
}

add_library_helper() (
  dep_name=$1
  cache_dir=$2
  local manifest=$3 archive="$cache_dir/$dep_name.tar.zst" tmp
  grep -Fxq "$dep_name" "$manifest" && return 0
  cd "$brew_cellar" || return 1
  tmp=$(mktemp "$archive.XXXXXX") || return 1
  trap 'rm -f "$tmp"' EXIT
  set -o pipefail
  if command -v gtar >/dev/null; then
    sudo gtar -I "zstd -T0" -cf "$tmp" "$dep_name"
  else
    sudo tar -cf - "$dep_name" | zstd -T0 > "$tmp"
  fi || return 1
  mv -f "$tmp" "$archive" && echo "$dep_name" >> "$manifest"
)

add_library() {
  lib=$1
  cache_dir=$2
  local dependencies
  dependencies=$(brew deps --formula --full-name --topological "$lib") || return 1
  IFS=' ' read -r -a deps_array <<<"${dependencies//$'\n'/ }"
  to_wait=()
  for dep_name in "${deps_array[@]}" "$lib"; do
    [[ " ${php_libraries[*]} " == *" $dep_name "* ]] && continue
    brew list "$dep_name" &>/dev/null || brew install --ignore-dependencies "$dep_name" || return 1
    dep_name="$(basename "$dep_name")"
    add_library_helper "$dep_name" "$cache_dir" "$3" &
    to_wait+=($!)
  done
  wait_for_jobs "${to_wait[@]}"
}

restore_library_helper() {
  dep_name=$1
  cache_dir=$2
  if ! [ -d "$brew_cellar/$dep_name" ]; then
    if command -v gtar >/dev/null; then
      sudo gtar -I "zstd -d" -xf "$cache_dir"/"$dep_name".tar.zst -C "$brew_cellar"
    else
      (
        set -o pipefail
        zstd -dcq "$cache_dir/$dep_name.tar.zst" | sudo tar -xf - -C "$brew_cellar"
      )
    fi || return 1
  fi
  if ! [ -d "$brew_prefix/opt/$dep_name" ]; then
    brew link --force --overwrite "$dep_name" 2>/dev/null || true
  fi
  if ! [ -d "$brew_prefix/opt/$dep_name" ]; then
    sudo ln -sf "$brew_cellar"/"$dep_name"/* "$brew_prefix"/opt/"$dep_name"
  fi  
}

restore_library() {
  cache_dir=$1
  to_wait=()
  while read -r dep_name; do
    [[ " ${php_libraries[*]} " == *" $dep_name "* ]] && continue
    restore_library_helper "$dep_name" "$cache_dir" &
    to_wait+=($!)
  done <"$cache_dir"/list
  wait_for_jobs "${to_wait[@]}"
}

setup_libraries() (
  extension=$1
  shift 1
  libraries_array=("$@")
  ext_deps_dir="$deps_cache_directory/$extension"
  sudo cp -a "$tap_dir"/"$ext_tap"/.github/deps/"$extension"/*.rb "$tap_dir"/"$core_tap"/Formula/ 2>/dev/null || true
  mkdir -p "$ext_deps_dir" || return 1
  echo "::group::Logs to set up libraries required for $extension"
  if ! [ -e "$ext_deps_dir"/list ]; then
    local manifest
    manifest=$(mktemp "$ext_deps_dir/list.XXXXXX") || return 1
    trap 'rm -f "$manifest"' EXIT
    for lib in "${libraries_array[@]}"; do
      add_library "$lib" "$ext_deps_dir" "$manifest" || return 1
    done
    mv -f "$manifest" "$ext_deps_dir/list" || return 1
  else
    restore_library "$ext_deps_dir" || return 1
  fi
  echo "::endgroup::"
  add_log "$tick" "${libraries_array[@]}"
)

setup_dependencies() {
  extensions=$1
  extension_dir=$2
  cache_directory=/tmp/extcache
  [[ -z "${extensions// /}" ]] && return
  IFS=' ' read -r -a extensions_array <<<"$(echo "$extensions" | sed -Ee "s/^|,\s*/ /g")"
  IFS=' ' read -r -a extensions_array <<<"$(filter_extensions "${extensions_array[@]}")"
  if [[ -n "${extensions_array[*]// /}" ]]; then
    local -a php_libraries
    IFS=' ' read -r -a php_libraries < "${script_dir:?}/../lists/darwin-php-libs" || return 1
    add_brew_tap "$php_tap"
    add_brew_tap "$ext_tap"        
    for extension in "${extensions_array[@]}"; do
      IFS=' ' read -r -a dependency_array <<<"$(get_dependencies "$extension")"
      libraries_array=()
      extension_array=()
      for item in "${dependency_array[@]}"; do
        [[ " ${php_libraries[*]} " == *" $item "* ]] && continue
        if ! [[ "$item" == *"shivammathur"* ]]; then
          libraries_array+=("$item")
        else
          formula_name="$(basename "$item")"
          grep -q AbstractPhpExtension "$tap_dir/$ext_tap/Formula/$formula_name.rb" && extension_array+=("$item") || libraries_array+=("$item")
        fi  
      done
      if [[ -n "${libraries_array[*]// /}" ]]; then
        step_log "Setup libraries for $extension"
        setup_libraries "$extension" "${libraries_array[@]}" || return 1
      fi
      if [[ -n "${extension_array[*]// /}" ]] && [ "${skip_dependency_extensions:=}" != "true" ]; then
        step_log "Setup extensions for $extension"
        setup_extensions "$extension" "$extension_dir" "${extension_array[@]}" || return 1
      fi
    done
  fi
}

self_hosted_helper() {
    :
}

export HOMEBREW_CHANGE_ARCH_TO_ARM=1
export HOMEBREW_DEVELOPER=1
export HOMEBREW_NO_ENV_HINTS=1
export HOMEBREW_NO_INSTALL_CLEANUP=1
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1

brew_prefix="$(brew --prefix)"
brew_cellar="$brew_prefix/Cellar"
tap_dir="$(brew --repository)"/Library/Taps
core_tap=homebrew/homebrew-core
php_tap=shivammathur/homebrew-php
ext_tap=shivammathur/homebrew-extensions
