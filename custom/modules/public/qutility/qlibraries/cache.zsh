# ==============================================================================
# qlibraries/cache.zsh — Atomic XDG Cache & State File I/O
# ==============================================================================
# Single responsibility: safe XDG directory resolution, percent-encoded cache
# keys, timestamp freshness checks, and atomic temp+rename writes.
# ==============================================================================

# Sets REPLY to ${XDG_CACHE_HOME:-$HOME/.cache}/<namespace>
_qlib_cache_dir() {
  emulate -L zsh
  REPLY="${XDG_CACHE_HOME:-$HOME/.cache}/$1"
}

# Sets REPLY to ${XDG_STATE_HOME:-$HOME/.local/state}/<namespace>
_qlib_state_dir() {
  emulate -L zsh
  REPLY="${XDG_STATE_HOME:-$HOME/.local/state}/$1"
}

# Encodes <key> into a safe single filename under <namespace>'s cache dir.
# Sets REPLY or returns 1 if key would exceed filesystem filename limits.
_qlib_cache_key_path() {
  emulate -L zsh
  setopt local_options no_multibyte
  local ns="$1" key="$2"
  [[ -n "$key" && "$key" != "." && "$key" != ".." ]] || return 1
  key="${key//\%/%25}"
  key="${key//\//%2F}"
  [[ "$key" == .* ]] && key="%2E${key#.}"
  (( ${#key} <= 200 )) || return 1
  REPLY="${XDG_CACHE_HOME:-$HOME/.cache}/${ns}/${key}"
}

# Returns 0 if the first line of $1 starts with an epoch timestamp younger than $2 sec.
_qlib_cache_is_fresh() {
  emulate -L zsh
  zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null || return 1
  local file="$1" stamp=""
  local -i ttl=${2:-0}
  [[ -r "$file" ]] || return 1
  IFS=$' \t' read -r stamp _ < "$file" 2>/dev/null || return 1
  [[ "$stamp" == <-> ]] && (( EPOCHSECONDS - stamp < ttl ))
}

# Ensures directory $1 exists using zsh/files when available (zero forks).
_qlib_cache_mkdir() {
  emulate -L zsh
  local dir="$1"
  [[ -d "$dir" ]] && return 0
  if zmodload -F zsh/files b:zf_mkdir 2>/dev/null; then
    zf_mkdir -p -- "$dir" 2>/dev/null
  else
    command mkdir -p -- "$dir" 2>/dev/null
  fi
}

# Atomically writes $2 into file $1 via PID-scoped temp file + rename.
_qlib_cache_write_atomic() {
  emulate -L zsh
  local file="$1" content="$2"
  _qlib_cache_mkdir "${file:h}" || return 1

  local tmp="${file}.tmp.$$.${RANDOM}"
  if ! print -rn -- "$content" >| "$tmp" 2>/dev/null; then
    if zmodload -F zsh/files b:zf_rm 2>/dev/null; then
      zf_rm -f -- "$tmp" 2>/dev/null
    else
      command rm -f -- "$tmp" 2>/dev/null
    fi
    return 1
  fi

  if zmodload -F zsh/files b:zf_mv 2>/dev/null; then
    if ! zf_mv -f -- "$tmp" "$file" 2>/dev/null; then
      zf_rm -f -- "$tmp" 2>/dev/null
      return 1
    fi
  else
    if ! command mv -f -- "$tmp" "$file" 2>/dev/null; then
      command rm -f -- "$tmp" 2>/dev/null
      return 1
    fi
  fi
}

# Removes a cache/state file or directory cleanly.
_qlib_cache_remove() {
  emulate -L zsh
  local target="$1"
  [[ -e "$target" || -L "$target" ]] || return 0
  if zmodload -F zsh/files b:zf_rm 2>/dev/null; then
    zf_rm -rf -- "$target" 2>/dev/null
  else
    command rm -rf -- "$target" 2>/dev/null
  fi
}

