# ==============================================================================
# Tool Integrations
# ==============================================================================
# PATH, Homebrew environment, and fpath are initialized in exports.nodefer.zsh.

(( $+commands[zoxide] ))  && _eval_cache zoxide init zsh --cmd cd
(( $+commands[thefuck] )) && _eval_cache thefuck --alias
(( $+commands[direnv] ))  && _eval_cache direnv hook zsh
(( $+commands[atuin] ))   && _eval_cache atuin init zsh --disable-ctrl-r --disable-up-arrow


# ==============================================================================
# Autoloaded Completions
# ==============================================================================

_cache_completion pixi pixi completion --shell zsh
_cache_completion jj   COMPLETE=zsh jj


# ==============================================================================
# Lazy-Loaded Runtimes
# ==============================================================================

export NVM_DIR="$HOME/.nvm"

if [[ -d "$NVM_DIR" ]]; then
  _lazy_load_nvm() {
    unfunction node npm npx yarn pnpm nvm 2>/dev/null
    [[ -s "$NVM_DIR/nvm.sh" ]] && source "$NVM_DIR/nvm.sh"
    [[ -s "$NVM_DIR/bash_completion" ]] && source "$NVM_DIR/bash_completion"
    "$@"
  }

  for cmd in node npm npx yarn pnpm nvm; do
    eval "$cmd() { _lazy_load_nvm $cmd \"\$@\" }"
  done
fi
