# ==============================================================================
# Plugin Registry
# ==============================================================================

typeset -g S_PLUGINS_DIRECTORY="${${_DOTFILES_INIT_SCRIPT:+${_DOTFILES_INIT_SCRIPT:h}}:-$HOME/dotfiles/custom}/static/zsh-custom/plugins"

# Pre-compinit plugins (loaded before _load_compinit). Entries support `||` fallbacks.
# Note: zsh-completions/src is added directly to $fpath in exports.nodefer.zsh.
typeset -ga S_PLUGINS_PRE_COMPINIT=(
  # Inline ghost suggestions
  "zsh-autosuggestions/zsh-autosuggestions.zsh"

  # Live completions
  "zsh-autocomplete/zsh-autocomplete.plugin.zsh"
)

# Post-compinit plugins (fzf-tab must load after compinit; syntax highlighter last).
typeset -ga S_PLUGINS_POST_COMPINIT=(
  # Tab completion menu
  "fzf-tab/fzf-tab.zsh"

  # Syntax highlighting (must load last to wrap widgets cleanly)
  "zsh-patina/zsh-patina.zsh || zsh-syntax-highlighting/zsh-syntax-highlighting.zsh"
)


# ==============================================================================
# Plugin Loader
# ==============================================================================

_source_plugin() {
  local entry="$1"
  local -a candidates=()
  local candidate target_file

  # Split and trim inside an isolated scope so local_options/extended_glob
  # never leak into or revert options set by the sourced plugin.
  () {
    emulate -L zsh -o extended_glob
    local raw
    for raw in "${(@s/||/)entry}"; do
      raw="${${raw##[[:space:]]#}%%[[:space:]]#}"
      raw="${raw#\^}"
      [[ -n "$raw" ]] && candidates+=("$raw")
    done
  }

  for candidate in "${candidates[@]}"; do
    target_file="$S_PLUGINS_DIRECTORY/$candidate"
    [[ -f "$target_file" ]] || continue

    if source "$target_file"; then
      return 0
    else
      print -u2 -r -- "[!] plugin :: initialisation failed for: $candidate. trying fallback..."
    fi
  done

  print -u2 -r -- "[Error] All candidates failed for plugin entry: $entry"
  return 1
}

# Re-binds autosuggestion widgets once after deferred modules (e.g. key-bindings.zsh)
# finish registering custom ZLE widgets.
_zsh_rebind_autosuggest() {
  (( $+functions[_zsh_autosuggest_bind_widgets] )) && _zsh_autosuggest_bind_widgets
}

# Schedules plugins individually via zsh-defer around compinit.
# precmd hooks fire once AFTER all plugins (including fzf-tab and syntax
# highlighter) are loaded so zsh-autocomplete's precmd hooks see the final
# widget/highlighting stack without clobbering fzf-tab.
_schedule_plugins() {
  [[ -o zle && "${TERM-}" != "dumb" ]] || return 0
  local entry
  (( $+functions[_zsh_on_idle] )) && _zsh_on_idle _zsh_rebind_autosuggest

  if [[ -o zle && -t 0 ]] && (( $+functions[zsh-defer] )); then
    for entry in "${S_PLUGINS_PRE_COMPINIT[@]}"; do
      zsh-defer -2dmpr _source_plugin "$entry"
    done
    zsh-defer -2dmpr _load_compinit
    for entry in "${S_PLUGINS_POST_COMPINIT[@]}"; do
      zsh-defer -2dmpr _source_plugin "$entry"
    done
    zsh-defer -2pr :
  else
    for entry in "${S_PLUGINS_PRE_COMPINIT[@]}"; do
      _source_plugin "$entry"
    done
    _load_compinit
    for entry in "${S_PLUGINS_POST_COMPINIT[@]}"; do
      _source_plugin "$entry"
    done
    local fn
    for fn in "${precmd_functions[@]}"; do
      (( $+functions[$fn] )) && "$fn"
    done
  fi
}
