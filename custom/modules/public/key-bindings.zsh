##########
### SETUP
##########

# Unset TTY control characters to allow custom keybindings (Ctrl-S/Q/Z/O).
# Applied once on initial load and once in precmd (outside ZLE) so Zsh
# updates its saved shttyinfo permanently.
_zsh_apply_stty_once() {
  zle 2>/dev/null && return 0
  [[ -t 0 ]] && stty stop undef start undef susp undef flush undef 2>/dev/null
  precmd_functions=(${precmd_functions:#_zsh_apply_stty_once})
}
_zsh_apply_stty() {
  [[ -t 0 ]] && stty stop undef start undef susp undef flush undef 2>/dev/null
  precmd_functions+=(_zsh_apply_stty_once)
}
_zsh_on_idle _zsh_apply_stty

# Standard navigation key bindings (terminfo + normal cursor mode)
[[ -n "${terminfo[kdch1]-}" ]] && bindkey "$terminfo[kdch1]" delete-char
[[ -n "${terminfo[khome]-}" ]] && bindkey "$terminfo[khome]" beginning-of-line
[[ -n "${terminfo[kend]-}" ]]  && bindkey "$terminfo[kend]"  end-of-line
bindkey '^[[H' beginning-of-line
bindkey '^[[F' end-of-line

# Ensure precmds are run after cd
fzf-redraw-prompt() {
  local precmd
  for precmd in $precmd_functions; do
    $precmd
  done
  zle reset-prompt
}
zle -N fzf-redraw-prompt

#########################################
#########################################
### CTRL-Z - Search for files/directories
#########################################
#########################################
 
if (( $+commands[zoxide] )); then
  function zoxide-filepicker {
    __zoxide_zi < "$TTY"
    zle fzf-redraw-prompt
  }
  zle -N zoxide-filepicker
  bindkey '^Z' zoxide-filepicker
fi

###########################################
###########################################
### CTRL-S - Tmux session manager
###########################################
###########################################
if (( $+commands[sesh] && $+commands[fzf-tmux] )); then
  function tmux-session-manager {
    local selected_session=$(sesh list --tmux --hide-attached --icons | fzf-tmux -p 100%,60% \
        --no-sort --ansi \
        --prompt=' ' --border="rounded" --border-label="<  >" --color="label:#caaafe" \
        --bind 'tab:down,btab:up' \
        --bind 'ctrl-s:change-prompt(  )+reload(sesh list --icons)' \
        --bind 'ctrl-d:execute(tmux kill-session -t {2..})+reload(sesh list --icons)' \
        --preview-window 'right:55%' \
        --preview 'sesh preview {}')

    if [[ -n "$selected_session" ]]; then
      sesh connect "$selected_session"
    fi
    zle redisplay
  }
  zle -N tmux-session-manager
  bindkey '^S' tmux-session-manager
fi

#########################################
#########################################
### CTRL-X - command line history search
#########################################
#########################################
_fzf_history_select_command_from_atuin() {
  local -a fzf_common_opts=("${(@)argv}")
  local selected_command=""

  local colour_purple=$(printf '\033[34m')
  local colour_pink=$(printf '\033[35m')
  local colour_reset=$(printf '\033[0m')
  local atuin_format_string="${colour_purple}{relativetime}${colour_reset} ${colour_pink}{duration}${colour_reset} {command}"

  local selected_output=$(
    atuin history list --reverse --print0 --format "$atuin_format_string" |
      fzf "${fzf_common_opts[@]}" \
          --ansi \
          --tac \
          --read0 \
          --border-label="<  >"
  )

  if [[ -n "$selected_output" ]]; then
    selected_command="${selected_output#* * }"
  fi

  print -r -- "$selected_command"
}

_fzf_history_select_command_from_fc() {
  local -a fzf_common_opts=("${(@)argv}")
  local selected_command=""

  selected_command=$(
    fc -l -n -r 1 | fzf "${fzf_common_opts[@]}" --border-label="<  >"
  )

  print -r -- "$selected_command"
}

fzf-history-widget() {
  local selected_command=""

  local -a fzf_base_opts=(
    --height=45%
    --tiebreak=index
    --query="$LBUFFER"
    --color="label:#caaafe"
    --prompt='  '
  )

  if command -v atuin &>/dev/null; then
    selected_command=$(_fzf_history_select_command_from_atuin "${fzf_base_opts[@]}")
  else
    selected_command=$(_fzf_history_select_command_from_fc "${fzf_base_opts[@]}")
  fi

  if [[ -n "$selected_command" ]]; then
    LBUFFER="${selected_command}"
  fi

  zle redisplay
}

zle     -N   fzf-history-widget
bindkey '^X' fzf-history-widget

###########################################
###########################################
### CTRL-O - clear scrollback
###########################################
###########################################
function clear-scrollback {
  clear
  zle redisplay
}
zle -N clear-scrollback
bindkey '^O' clear-scrollback

###########################################
###########################################
### CTRL-E - open CLI in $EDITOR
###########################################
###########################################
autoload -U edit-command-line
zle -N edit-command-line
bindkey '^E' edit-command-line

###########################################
###########################################
### UP/DOWN ARROWS - open Atuin history
###########################################
###########################################
_atuin_search_with_clear() {
  # Clear zsh-autosuggestions ghost text before Atuin replaces the buffer.
  zle autosuggest-clear 2>/dev/null || true
  if (( $+widgets[_atuin_search_widget] )); then
    zle _atuin_search_widget
  else
    zle up-line-or-history
  fi
}
if (( $+commands[atuin] )); then
  zle -N _atuin_search_with_clear
  bindkey '^[[A' _atuin_search_with_clear  # Up arrow
  bindkey '^[OA' _atuin_search_with_clear  # Up arrow (alternate terminfo)
fi