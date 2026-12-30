export ZSH_EVALCACHE_DIR=${ZSH_EVALCACHE_DIR:-"$HOME/.cache/.zsh-evalcache"}
export ZSH_FPATH_CACHE_DIR=${ZSH_FPATH_CACHE_DIR:-"$HOME/.cache/zsh-fpath"}

# ==============================================================================
# _eval_cache
# ==============================================================================
# Caches the stdout of a tool init command as zcompiled bytecode, automatically
# invalidating when the resolved binary path or mtime changes (including
# Homebrew Cellar symlink upgrades).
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
  local real_bin="$bin"
  [[ -e "$bin" ]] && real_bin="${bin:A}"

  # Include resolved real_bin in key so symlink version switches (e.g. Homebrew Cellar)
  # invalidate automatically even when bottle build mtimes are older than the cache.
  # When the sanitized key exceeds 96 chars, embed a pure-Zsh 64-bit FNV-1a hash
  # of the full key_src so truncated middle segments (e.g. env overrides) never collide.
  local key_src="${real_bin}|${data}"
  local key="${key_src//[^A-Za-z0-9_.-]/_}"
  if (( ${#key} > 96 )); then
    local -i _h=1469598103934665603 _i=1 _n=${#key_src}
    local _c=""
    while (( _i <= _n )); do
      _c="${key_src[_i]}"
      (( _h = ((_h ^ #_c) * 1099511628211) & 0x7fffffffffffffff ))
      (( ++_i ))
    done
    local _hex=""
    printf -v _hex '%016x' "$_h"
    key="${key[1,40]}_${_hex}_${key[-32,-1]}"
  fi

  local cache_file="$ZSH_EVALCACHE_DIR/v3-${name##*/}-${key}.zsh"

  if [[ "${ZSH_EVALCACHE_DISABLE-}" == "true" ]]; then
    local out=""
    out="$(eval "${(j: :)${(@q)@}}" 2>/dev/null)" && [[ -n "$out" ]] || return 1
    eval "$out" 2>/dev/null
    return $?
  fi

  local is_shell_callable=0
  (( $+functions[$name] || $+builtins[$name] )) && is_shell_callable=1

  if [[ -f "$cache_file" && -s "$cache_file" ]]; then
    if (( is_shell_callable )) || { [[ -f "$real_bin" && -x "$real_bin" ]] && [[ ! "$real_bin" -nt "$cache_file" ]]; }; then
      source "$cache_file" 2>/dev/null
      return $?
    fi
  fi

  if (( is_shell_callable )) || [[ -f "$real_bin" && -x "$real_bin" ]]; then
    [[ -d "$ZSH_EVALCACHE_DIR" ]] || mkdir -p "$ZSH_EVALCACHE_DIR"
    local tmp_file="${cache_file}.tmp.$$.$RANDOM"
    if eval "${(j: :)${(@q)@}}" >| "$tmp_file" 2>/dev/null && [[ -s "$tmp_file" ]]; then
      mv -f "$tmp_file" "$cache_file"
      if ! zcompile -UR "$cache_file" 2>/dev/null; then
        rm -f "${cache_file}.zwc"
      fi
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
    [[ -f "$bin" && -x "$bin" ]] || continue
    if (( use_cache )) && (( $+functions[_eval_cache] )); then
      _eval_cache "$bin" "${args[@]}" 2>/dev/null
    else
      local out=""
      out="$("$bin" "${args[@]}" 2>/dev/null)" && [[ -n "$out" ]] || return 1
      eval "$out" 2>/dev/null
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
# asynchronously on idle whenever the underlying binary or symlink updates.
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
  local name gen cmd bin real_bin target stamp_file prev_bin

  for name gen in "${(@kv)_ZSH_COMPLETION_GENERATORS}"; do
    for cmd in "${(@Q)${(z)gen}}"; do
      [[ "$cmd" == *=* ]] || break
    done
    bin="${commands[$cmd]:-$cmd}"
    [[ -f "$bin" && -x "$bin" ]] || continue
    real_bin="${bin:A}"

    target="$fdir/_$name"
    stamp_file="$fdir/.${name}.bin"
    prev_bin=""
    [[ -r "$stamp_file" ]] && prev_bin="$(<"$stamp_file")"

    if [[ ! -s "$target" || "$real_bin" -nt "$target" || "$prev_bin" != "$real_bin" ]]; then
      stale+=("$name")
    fi
  done

  (( ${#stale} )) || return 0

  (
    mkdir -p "$fdir"
    local updated=0
    for name in "${stale[@]}"; do
      target="$fdir/_$name"
      local tmp="${target}.tmp.$$.$RANDOM"
      if eval "${_ZSH_COMPLETION_GENERATORS[$name]}" >| "$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
        mv -f "$tmp" "$target"
        for cmd in "${(@Q)${(z)_ZSH_COMPLETION_GENERATORS[$name]}}"; do
          [[ "$cmd" == *=* ]] || break
        done
        bin="${commands[$cmd]:-$cmd}"
        [[ -e "$bin" ]] && print -r -- "${bin:A}" >| "$fdir/.${name}.bin"
        updated=1
      else
        rm -f "$tmp"
      fi
    done
    # Invalidate compdumps so the next compinit indexes updated completions
    if (( updated )); then
      local alt_dump="${_comp_dumpfile:-${XDG_CACHE_HOME:-$HOME/.cache}/zsh/compdump}"
      rm -f "${ZDOTDIR:-$HOME}/.zcompdump" "${ZDOTDIR:-$HOME}/.zcompdump.zwc" \
            "$alt_dump" "${alt_dump}.zwc"
    fi
  ) &!
}
