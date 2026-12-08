###
### Fix suggestion flickering with zsh-autosuggestions
###
### Whenever the buffer is modified, zsh-autosuggestions clears the suggestion
### and asynchronously fetches a new one. It does optimise for the case where
### we're typing forwards into the suggestion, but not for backspacing, which
### means the suggestion is wiped and then redrawn a split second later.
###
### Therefore if the previous suggestion still matches what's left in the
### buffer after it's been modified, we keep showing it until the new one
### arrives. Ideally this would be fixed in zsh-autosuggestions itself, but
### wrapping the function saves us from maintaining a fork of the plugin.
###
(( $+functions[_zsh_autosuggest_modify] )) && {
  functions[_zsh_autosuggest_modify_original]=$functions[_zsh_autosuggest_modify]

  _zsh_autosuggest_modify() {
    local previous_suggestion="$POSTDISPLAY"
    local previous="$BUFFER$POSTDISPLAY"

    _zsh_autosuggest_modify_original "$@"
    local -i retval=$?

    # there wasn't a suggestion to keep in the first place, without this
    # the character which was just deleted would be shown as a suggestion.
    [[ -n "$previous_suggestion" ]] || return $retval

    # the suggestion was kept (or there's nothing to suggest for)
    [[ -z "$POSTDISPLAY" && -n "$BUFFER" ]] || return $retval

    # zsh-autosuggestions won't fetch a new suggestion in these cases, which
    # means we'd be left showing a stale one.
    [[ -z "${_ZSH_AUTOSUGGEST_DISABLED+x}" ]] || return $retval
    [[ -z "$ZSH_AUTOSUGGEST_BUFFER_MAX_SIZE" ]] || (( $#BUFFER <= ZSH_AUTOSUGGEST_BUFFER_MAX_SIZE )) || return $retval

    if [[ "$previous" == "$BUFFER"?* ]]; then
      POSTDISPLAY="${previous:$#BUFFER}"
    fi

    return $retval
  }
}

###
### Fix stale suggestion highlighting
###
### zsh-autosuggestions only ever removes the last highlight it added, however
### zsh-autocomplete takes a copy of the highlights before fetching the live
### completions and restores them afterwards. Because we now keep the old
### suggestion around (see above), that copy can include its highlight, which
### gets restored after zsh-autosuggestions has moved on to a new one, and is
### then never removed - leaving grey characters in the buffer once the
### suggestion is accepted.
###
### Therefore we remove every highlight which was added by zsh-autosuggestions
### rather than just the last one.
###
(( $+functions[_zsh_autosuggest_highlight_reset] )) && {
  functions[_zsh_autosuggest_highlight_reset_original]=$functions[_zsh_autosuggest_highlight_reset]

  _zsh_autosuggest_highlight_reset() {
    _zsh_autosuggest_highlight_reset_original "$@"
    region_highlight=( "${(@)region_highlight:#<-> <-> $ZSH_AUTOSUGGEST_HIGHLIGHT_STYLE}" )
  }
}
