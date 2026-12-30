# ==============================================================================
# Environment
# ==============================================================================

# Preserve terminal-provided TERM and TERMINFO (e.g. tmux-256color or Ghostty's
# bundled terminfo); only supply a safe default when TERM is unset.
[[ -n "${TERM-}" ]] || export TERM="xterm-256color"

export EDITOR="nvim"
[[ -n "${TTY-}" ]] && export GPG_TTY="$TTY"

# Bind autosuggestion widgets once rather than re-binding on every precmd
export ZSH_AUTOSUGGEST_MANUAL_REBIND=1


# ==============================================================================
# History & Shell Options
# ==============================================================================

HISTSIZE=1000000
SAVEHIST=1000000

setopt AUTO_PUSHD               # Push old directory onto stack on cd
setopt PUSHD_IGNORE_DUPS        # Omit duplicate entries from directory stack
setopt PUSHD_SILENT             # Do not print directory stack after pushd/popd
setopt AUTOCD                   # Change directory by typing a bare path
setopt NO_BEEP                  # Disable terminal bell on ZLE errors

setopt EXTENDED_HISTORY         # Record command timestamps and durations
setopt APPEND_HISTORY           # Append to HISTFILE rather than overwriting
setopt INC_APPEND_HISTORY_TIME  # Write commands with duration once finished
setopt HIST_IGNORE_SPACE        # Ignore commands prefixed with a space
setopt INTERACTIVE_COMMENTS     # Allow '#' comments in interactive shells


# ==============================================================================
# PATH & fpath
# ==============================================================================

typeset -gU path fpath

# Homebrew (Apple Silicon, Linuxbrew, or Intel macOS)
() {
  local brew_prefix=""
  if [[ -d "/opt/homebrew" ]]; then
    brew_prefix="/opt/homebrew"
  elif [[ -d "/home/linuxbrew/.linuxbrew" ]]; then
    brew_prefix="/home/linuxbrew/.linuxbrew"
  elif [[ -d "/usr/local/Homebrew" ]]; then
    brew_prefix="/usr/local"
  fi
  [[ -n "$brew_prefix" ]] || return 0

  if [[ -z "${HOMEBREW_PREFIX-}" ]]; then
    export HOMEBREW_PREFIX="$brew_prefix"
    export HOMEBREW_CELLAR="$brew_prefix/Cellar"
    if [[ -d "$brew_prefix/Homebrew" ]]; then
      export HOMEBREW_REPOSITORY="$brew_prefix/Homebrew"
    else
      export HOMEBREW_REPOSITORY="$brew_prefix"
    fi
    [[ -n "${MANPATH-}" ]] && export MANPATH=":${MANPATH#:}"
    export INFOPATH="$brew_prefix/share/info:${INFOPATH:-}"
  fi
  fpath=("$brew_prefix/share/zsh/site-functions" $fpath)
  path=("$brew_prefix/bin" "$brew_prefix/sbin" $path)
}

# User & tool binaries
path+=(
  "$HOME/.cargo/bin"(N-/)
  "$HOME/go/bin"(N-/)
  "$HOME/.local/bin"(N-/)
  "$HOME/.bun/bin"(N-/)
  "$HOME/.pixi/bin"(N-/)
  "$HOME/.radicle/bin"(N-/)
  "/usr/local/bin"(N-/)
  "$HOME/.antigravity/antigravity/bin"(N-/)
  "/Applications/Visual Studio Code.app/Contents/Resources/app/bin"(N-/)
)

# Completion search paths (prepend ahead of system defaults so custom/newer
# completions take precedence; include cache dir unconditionally for first boot)
() {
  local custom_dir="${${_DOTFILES_INIT_SCRIPT:+${_DOTFILES_INIT_SCRIPT:h}}:-$HOME/dotfiles/custom}"
  fpath=(
    "$custom_dir/static/fpath"(N-/)
    "$custom_dir/static/zsh-custom/plugins/zsh-completions/src"(N-/)
    "${ZSH_FPATH_CACHE_DIR:-$HOME/.cache/zsh-fpath}"
    "$HOME/.bun"(N-/)
    $fpath
  )
}
