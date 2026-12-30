function gtk() {
  eval "$(ssh-agent -s)"
  ssh-add ~/.ssh/zv
}

ssh() {
  local rc=0
  if [[ -z "${TMUX-}" && -n "${GHOSTTY_BIN_DIR-}" && "${GHOSTTY_SHELL_FEATURES-}" == *ssh-* \
        && -x "${GHOSTTY_BIN_DIR}/ghostty" ]]; then
    local -a flags=()
    [[ "${GHOSTTY_SHELL_FEATURES-}" != *ssh-env* ]]      && flags+=(--forward-env=false)
    [[ "${GHOSTTY_SHELL_FEATURES-}" != *ssh-terminfo* ]] && flags+=(--terminfo=false)
    "${GHOSTTY_BIN_DIR}/ghostty" +ssh "${flags[@]}" -- "$@" || rc=$?
  else
    command ssh "$@" || rc=$?
  fi

  # When interactive SSH exits (whether cleanly, killed, or dropped via timeout),
  # if the host was using tmux and it wasn't gracefully exited, mouse reporting
  # can remain enabled. Reset mouse reporting modes only when stdout is a TTY.
  [[ -t 1 ]] && printf '\e[?1000l\e[?1002l\e[?1015l\e[?1006l'
  return $rc
}
