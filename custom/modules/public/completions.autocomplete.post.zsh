###
### Fix cursor flickering with zsh-autocomplete
###
### When zsh-autocomplete draws the live completions, zsh moves the cursor
### below the prompt, prints the list, and then moves the cursor back up.
### Ghostty can render a frame halfway through this, which means the cursor
### shows up below the prompt for a split second.
###
### Therefore we wrap the redraw in the synchronized output sequences (DEC
### mode 2026), which tells the terminal to hold off rendering until the whole
### list has been drawn.
###
### NOTE: This file can't be marked as '.nodefer.' - zsh-autocomplete only
### registers its widgets on the first precmd, so the widget doesn't exist
### to be wrapped until after the prompt is ready.
###
_autocomplete_sync_redraw() {
  builtin print -n '\e[?2026h'
  {
    .autocomplete:async:complete:fd-widget "$@"
  } always {
    builtin print -n '\e[?2026l'
  }
}

if (( $+widgets[.autocomplete:async:complete:fd-widget] )); then
  zle -N .autocomplete:async:complete:fd-widget _autocomplete_sync_redraw
fi
