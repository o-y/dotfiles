# Skip macOS /etc/zprofile and /etc/zshrc (which fork path_helper and locale).
[[ "$OSTYPE" == darwin* ]] || return

setopt NO_GLOBAL_RCS COMBINING_CHARS
disable log
export LANG="${LANG:-C.UTF-8}"

if [[ -o login ]]; then
  typeset -gU path
  () {
    local f
    for f in /etc/paths /etc/paths.d/*(N); do
      path+=(${(f)"$(<$f)"})
    done
  }
fi
