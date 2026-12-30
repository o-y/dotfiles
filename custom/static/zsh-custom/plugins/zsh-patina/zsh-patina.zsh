() {
  local cache_sock_key="${XDG_RUNTIME_DIR-}|${TMPDIR-}"
  local sock_dir="${XDG_RUNTIME_DIR:-${TMPDIR-}}"
  if [[ -z "$sock_dir" ]]; then
    if [[ "$OSTYPE" == darwin* ]]; then
      sock_dir="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || print -r -- /tmp)"
    else
      sock_dir="/tmp"
    fi
  fi

  local patina_bin="" candidate
  for candidate in \
    "${commands[zsh-patina]-}" \
    "/opt/homebrew/bin/zsh-patina" \
    "/usr/local/bin/zsh-patina" \
    "$HOME/.cargo/bin/zsh-patina"; do
    if [[ -n "$candidate" && -f "$candidate" && -x "$candidate" ]]; then
      patina_bin="$candidate"
      break
    fi
  done
  [[ -n "$patina_bin" ]] || return 1

  # Key the eval cache by runtime socket environment so TMPDIR/XDG_RUNTIME_DIR
  # changes across sessions automatically regenerate the embedded socket_path.
  if (( $+functions[_eval_cache] )); then
    _eval_cache _PATINA_SOCK_DIR="$cache_sock_key" "$patina_bin" activate 2>/dev/null || return 1
  else
    local out=""
    out="$("$patina_bin" activate 2>/dev/null)" && [[ -n "$out" ]] || return 1
    eval "$out" 2>/dev/null || return 1
  fi

  [[ -S "${sock_dir%/}/zsh-patina/daemon.sock" \
     || -S "${sock_dir%/}/zsh-patina-${UID}/daemon.sock" ]] \
    || ("$patina_bin" start </dev/null &>/dev/null &!)
}
