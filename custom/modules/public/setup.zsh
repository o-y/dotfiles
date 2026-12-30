# ==============================================================================
# Tool Integrations
# ==============================================================================
# PATH, Homebrew environment, and fpath are initialized in exports.nodefer.zsh.

(( $+commands[zoxide] ))  && _eval_cache zoxide init zsh --cmd cd
(( $+commands[thefuck] )) && _eval_cache thefuck --alias
(( $+commands[direnv] ))  && _eval_cache direnv hook zsh
(( $+commands[atuin] ))   && _eval_cache atuin init zsh --disable-ctrl-r --disable-up-arrow
(( $+commands[jj] ))      && _eval_cache COMPLETE=zsh jj


# ==============================================================================
# Autoloaded Completions
# ==============================================================================

_cache_completion pixi pixi completion --shell zsh


# ==============================================================================
# Lazy-Loaded Runtimes
# ==============================================================================

export NVM_DIR="$HOME/.nvm"

if [[ -s "$NVM_DIR/nvm.sh" ]]; then
  _lazy_load_nvm() {
    unfunction node npm npx yarn pnpm nvm 2>/dev/null
    [[ -s "$NVM_DIR/nvm.sh" ]] && source "$NVM_DIR/nvm.sh"
    if [[ -s "$NVM_DIR/bash_completion" ]]; then
      (( $+functions[complete] )) || { autoload -Uz bashcompinit && bashcompinit; }
      source "$NVM_DIR/bash_completion"
    fi
    "$@"
  }

  () {
    local cmd
    for cmd in node npm npx yarn pnpm nvm; do
      eval "$cmd() { _lazy_load_nvm $cmd \"\$@\" }"
    done
  }
fi
