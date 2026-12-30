# Skip macOS /etc/zprofile and /etc/zshrc (which fork path_helper and locale).
[[ "$OSTYPE" == darwin* ]] || return 0

setopt NO_GLOBAL_RCS COMBINING_CHARS
disable log
export LANG="${LANG:-C.UTF-8}"

if [[ -o login ]]; then
  typeset -gU path
  if [[ -f "$HOME/.zsh_darwin_paths.zsh" \
        && ! /etc/paths -nt "$HOME/.zsh_darwin_paths.zsh" \
        && ! /etc/paths.d -nt "$HOME/.zsh_darwin_paths.zsh" ]]; then
    source "$HOME/.zsh_darwin_paths.zsh"
  else
    () {
      local -a sys_paths=()
      local f
      for f in /etc/paths /etc/paths.d/*(N-.); do
        [[ -f "$f" && -r "$f" ]] && sys_paths+=(${(f)"$(<$f)"})
      done
      (( ${#sys_paths} )) && path=("${sys_paths[@]}" "${path[@]}")
    }
  fi
fi
