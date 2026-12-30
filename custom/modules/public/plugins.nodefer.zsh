# ==============================================================================
# Plugin Registry
# ==============================================================================

typeset -g S_PLUGINS_DIRECTORY="$HOME/dotfiles/custom/static/zsh-custom/plugins"

# Entries support `||` fallback chains.
# Note: zsh-completions/src is added directly to $fpath in exports.nodefer.zsh.
typeset -ga S_PLUGINS=(
  # Syntax highlighting
  "zsh-patina/zsh-patina.zsh || zsh-syntax-highlighting/zsh-syntax-highlighting.zsh"

  # Inline ghost suggestions
  "zsh-autosuggestions/zsh-autosuggestions.zsh"

  # Live completions
  "zsh-autocomplete/zsh-autocomplete.plugin.zsh"

  # Tab completion menu
  "fzf-tab/fzf-tab.zsh"
)


# ==============================================================================
# Plugin Loader
# ==============================================================================

_source_plugin() {
  setopt local_options extended_glob
  local entry="$1"
  local -a candidates=("${(@s/||/)entry}")
  local candidate target_file

  for candidate in "${candidates[@]}"; do
    # Strip surrounding whitespace and any optional leading '^'
    candidate="${${candidate##[[:space:]]#}%%[[:space:]]#}"
    candidate="${candidate#\^}"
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

# Schedules each plugin individually via zsh-defer, followed by compinit
# (with precmd hooks enabled so completion plugins initialize their widgets).
_schedule_plugins() {
  local entry
  if (( $+functions[zsh-defer] )); then
    for entry in "${S_PLUGINS[@]}"; do
      zsh-defer -dmpr _source_plugin "$entry"
    done
    zsh-defer -pr _load_compinit
  else
    for entry in "${S_PLUGINS[@]}"; do
      _source_plugin "$entry"
    done
    _load_compinit
  fi
}
