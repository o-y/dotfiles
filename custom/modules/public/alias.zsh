alias py=python3
alias pip=pip3
alias f=fuck
alias c=clear

# clean
alias hoover='ps -u "$USER" -o pid,comm | grep -E "/Applications/|/Users/" | grep -vE "Google Chrome|Ghostty|Terminal|tmux|nvim" | awk "{print \$1}" | xargs -r kill -9 2>/dev/null'
alias dry-hoover='ps -u "$USER" -o pid,comm | grep -E "/Applications/|/Users/" | grep -vE "Google Chrome|Ghostty|Terminal|tmux|nvim" | awk "{print \$1}" | xargs -r ps -p'

# profile
alias zsh_profile="ZSH_PROFILE=1 zsh -i -c exit"
alias zsh_bench="hyperfine --runs 150 --warmup 40 'zsh -i -c exit'"

# cd util
mkcd() {
  mkdir -p -- "$@" && cd -- "${@[-1]}"
}

# ls -> qls | eza | ls
ls() {
  if [[ ! -t 1 ]]; then
    command ls "$@"
    return $?
  fi

  local -i fell_back=0
  if (( $+functions[__qls_ensure_bin] )); then
    local REPLY=""
    if __qls_ensure_bin 0; then
      "$REPLY" --fallback-on-unknown "$@"
      local -i rc=$?
      (( rc != 64 )) && return $rc
      fell_back=1
    fi
  fi

  if (( ! fell_back && $+commands[eza] )); then
    eza --color=auto --group-directories-first "$@"
  elif [[ "$OSTYPE" == darwin* ]]; then
    command ls -G "$@"
  else
    command ls --color=auto "$@"
  fi
}
