# ==============================================================================
# qlibraries/completion.zsh — Zsh Completion Styling & Ordered Descriptors
# ==============================================================================
# Single responsibility: thin presentation helpers for Zsh compsys compatible
# with both zsh-autocomplete (live dropdown) and fzf-tab.
# ==============================================================================

typeset -g _QLIB_COMP_COLOUR_NAME='36'
typeset -g _QLIB_COMP_COLOUR_VALUE='32'
typeset -g _QLIB_COMP_COLOUR_DIM='38;5;244'
typeset -g _QLIB_COMP_COLOUR_WARN='33'

# Prepends fixed-width column colours for <group> onto _comp_colors so earlier
# global list-colors rules (like '-- ' matching) cannot hijack custom columns.
# Usage: _qlib_comp_list_colours <group> [<width> <sgr>]... <rest_sgr>
_qlib_comp_list_colours() {
  zmodload -i zsh/complist 2>/dev/null

  local group="$1" pattern="(#b)" colours=""
  shift
  while (( $# > 1 )); do
    pattern+="(?(#c$1))"
    colours+="=$2"
    shift 2
  done

  _comp_colors=( "(${group})=${pattern}(*)=0${colours}=$1" "${_comp_colors[@]}" )
}

# Completes an ordered list of 'value:description' pairs without resorting.
# Usage: _qlib_comp_values <tag> <description> <value:desc>...
_qlib_comp_values() {
  local tag="$1" description="$2"
  shift 2
  local -a values=("$@")
  _describe -V -t "$tag" "$description" values
}

# Returns 0 when completion is running inside zsh-autocomplete's live async
# dropdown (as opposed to an explicit Tab press).
_qlib_comp_is_live() {
  [[ "${WIDGET:-}" == *autocomplete* ]]
}

