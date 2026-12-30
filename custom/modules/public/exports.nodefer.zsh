# ==============================================================================
# Environment
# ==============================================================================

# Terminal capabilities (forwarded by Ghostty; if `clear` fails on a remote, run:
# TERMINFO="/Applications/Ghostty.app/Contents/Resources/terminfo" infocmp -x xterm-ghostty | tic -x -)
export TERM="xterm-ghostty"
export TERMINFO="/usr/share/terminfo"

export EDITOR="nvim"
export GPG_TTY="$TTY"

# Bind autosuggestion widgets once rather than re-binding on every precmd
export ZSH_AUTOSUGGEST_MANUAL_REBIND=1


# ==============================================================================
# History & Shell Options
# ==============================================================================

HISTFILE="$HOME/.zsh_history"
HISTSIZE=1000000
SAVEHIST=1000000

setopt AUTO_PUSHD               # Push old directory onto stack on cd
setopt PUSHD_IGNORE_DUPS        # Omit duplicate entries from directory stack
setopt PUSHD_SILENT             # Do not print directory stack after pushd/popd
setopt AUTOCD                   # Change directory by typing a bare path
setopt NO_BEEP                  # Disable terminal bell on ZLE errors

setopt EXTENDED_HISTORY         # Record command timestamps and durations
setopt APPEND_HISTORY           # Append to HISTFILE rather than overwriting
setopt INC_APPEND_HISTORY       # Write each command to HISTFILE immediately
setopt HIST_IGNORE_SPACE        # Ignore commands prefixed with a space
setopt INTERACTIVE_COMMENTS     # Allow '#' comments in interactive shells


# ==============================================================================
# PATH & fpath
# ==============================================================================

typeset -gU path fpath

# Homebrew (ensure /opt/homebrew/bin precedes /usr/bin)
if [[ -d "/opt/homebrew" ]]; then
  if [[ -z "${HOMEBREW_PREFIX-}" ]]; then
    export HOMEBREW_PREFIX="/opt/homebrew"
    export HOMEBREW_CELLAR="/opt/homebrew/Cellar"
    export HOMEBREW_REPOSITORY="/opt/homebrew"
    [[ -n "${MANPATH-}" ]] && export MANPATH=":${MANPATH#:}"
    export INFOPATH="/opt/homebrew/share/info:${INFOPATH:-}"
  fi
  fpath=("/opt/homebrew/share/zsh/site-functions" $fpath)
  path=("/opt/homebrew/bin" "/opt/homebrew/sbin" $path)
fi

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

# Completion search paths (populated before compinit)
fpath+=(
  "$HOME/dotfiles/custom/static/fpath"(N-/)
  "$HOME/dotfiles/custom/static/zsh-custom/plugins/zsh-completions/src"(N-/)
  "${ZSH_FPATH_CACHE_DIR:-$HOME/.cache/zsh-fpath}"(N-/)
  "$HOME/.bun"(N-/)
)
