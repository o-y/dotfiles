export ZSH_EVALCACHE_DIR=${ZSH_EVALCACHE_DIR:-"$HOME/.cache/.zsh-evalcache"}
export ZSH_FPATH_CACHE_DIR=${ZSH_FPATH_CACHE_DIR:-"$HOME/.cache/zsh-fpath"}

# ==============================================================================
# _eval_cache
# ==============================================================================
# Caches the stdout of a tool init command as zcompiled bytecode, automatically
# invalidating the cache when the underlying binary's mtime advances.
#
# Usage:
#   _eval_cache [NAME=VALUE]... COMMAND [ARG]...
#
# Environment Variables:
#   ZSH_EVALCACHE_DIR     - Cache directory (default: ~/.cache/.zsh-evalcache)
#   ZSH_EVALCACHE_DISABLE - Set to "true" to bypass cache
# ==============================================================================
_eval_cache() {
  local data="$*" name
  for name in "$@"; do
    [[ "$name" == *=* ]] || break
  done

  local bin="${commands[$name]:-$name}"
  local key="${data//[^A-Za-z0-9_.-]/_}"
  (( ${#key} > 96 )) && key="${key[1,64]}_${#key}_${key[-24,-1]}"

  local cache_file="$ZSH_EVALCACHE_DIR/v2-${name##*/}-${key}.zsh"

  if [[ "$ZSH_EVALCACHE_DISABLE" == "true" ]]; then
    eval "$(eval ${(q)@} 2>/dev/null)" 2>/dev/null
    return $?
  fi

  if [[ -f "$cache_file" ]] && [[ ! -e "$bin" || ! "$bin" -nt "$cache_file" ]]; then
    source "$cache_file" 2>/dev/null
    return $?
  fi

  if (( $+commands[$name] || $+functions[$name] || $+builtins[$name] )) || [[ -x "$name" ]]; then
    [[ -d "$ZSH_EVALCACHE_DIR" ]] || mkdir -p "$ZSH_EVALCACHE_DIR"
    local tmp_file="${cache_file}.tmp.$$"
    if eval ${(q)@} >| "$tmp_file" 2>/dev/null; then
      mv -f "$tmp_file" "$cache_file"
      zcompile -UR "$cache_file" 2>/dev/null
      source "$cache_file" 2>/dev/null
      return $?
    fi
    rm -f "$tmp_file"
    return 1
  fi
  return 1
}

# ==============================================================================
# _eval_binary
# ==============================================================================
# Finds the first executable binary from candidate paths and evaluates its init
# output (cached via _eval_cache unless --no-eval-cache is passed).
#
# Usage:
#   _eval_binary [--no-eval-cache] PATH_CANDIDATE... -- INIT_ARG...
# ==============================================================================
_eval_binary() {
  local -a candidates=() args=()
  local parsing_paths=1 use_cache=1 arg bin

  for arg in "$@"; do
    if [[ "$arg" == "--" && $parsing_paths -eq 1 ]]; then
      parsing_paths=0
      continue
    fi

    if (( parsing_paths )); then
      if [[ "$arg" == "--no-eval-cache" ]]; then
        use_cache=0
      elif [[ -n "$arg" ]]; then
        candidates+=("${~arg}")
      fi
    else
      args+=("$arg")
    fi
  done

  for bin in "${candidates[@]}"; do
    [[ -x "$bin" ]] || continue
    if (( use_cache )) && (( $+functions[_eval_cache] )); then
      _eval_cache "$bin" "${args[@]}" 2>/dev/null
    else
      eval "$("$bin" "${args[@]}" 2>/dev/null)" 2>/dev/null
    fi
    return $?
  done

  return 1
}

# ==============================================================================
# _cache_completion
# ==============================================================================
# Registers a CLI completion generator to be cached as an autoloadable fpath
# file ($ZSH_FPATH_CACHE_DIR/_<name>). Missing or outdated files are refreshed
# asynchronously on idle whenever the underlying binary updates.
#
# Usage:
#   _cache_completion <name> [ENV=VALUE]... <command> [args...]
# ==============================================================================
typeset -gA _ZSH_COMPLETION_GENERATORS=()

_cache_completion() {
  local name="$1"; shift
  _ZSH_COMPLETION_GENERATORS[$name]="${(j: :)${(q)@}}"
}

_zsh_refresh_completion_caches() {
  (( ${#_ZSH_COMPLETION_GENERATORS} )) || return 0
  local fdir="$ZSH_FPATH_CACHE_DIR"
  local -a stale=()
  local name gen cmd bin target

  for name gen in "${(@kv)_ZSH_COMPLETION_GENERATORS}"; do
    for cmd in "${(@Q)${(z)gen}}"; do
      [[ "$cmd" == *=* ]] || break
    done
    bin="${commands[$cmd]:-$cmd}"
    [[ -x "$bin" ]] || continue

    target="$fdir/_$name"
    [[ ! -f "$target" || "$bin" -nt "$target" ]] && stale+=("$name")
  done

  (( ${#stale} )) || return 0

  (
    mkdir -p "$fdir"
    local updated=0
    for name in "${stale[@]}"; do
      target="$fdir/_$name"
      if eval "${_ZSH_COMPLETION_GENERATORS[$name]}" >| "${target}.tmp.$$" 2>/dev/null; then
        mv -f "${target}.tmp.$$" "$target"
        updated=1
      else
        rm -f "${target}.tmp.$$"
      fi
    done
    # Invalidate zcompdump so the next compinit indexes updated completions
    (( updated )) && rm -f "${ZDOTDIR:-$HOME}/.zcompdump" "${ZDOTDIR:-$HOME}/.zcompdump.zwc"
  ) &!
}
