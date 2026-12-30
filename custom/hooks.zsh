# ==============================================================================
# Idle Hook Registry
# ==============================================================================

typeset -ga _zsh_idle_hooks=()

# Registers one or more functions to run during the deferred idle stage.
_zsh_on_idle() {
  _zsh_idle_hooks+=("$@")
}

_zsh_defer_stage_idle() {
  local fn
  for fn in "${_zsh_idle_hooks[@]}"; do
    (( $+functions[$fn] )) && "$fn"
  done
}


# ==============================================================================
# Completions
# ==============================================================================

_load_compinit() {
  setopt local_options extended_glob

  zstyle ':completion:*' completer _expand _complete _ignored _correct _approximate

  # Colour the completion lists; fall back to a custom palette when LS_COLORS is unset
  local -a list_colours=(${(s.:.)LS_COLORS})
  (( $#list_colours )) || list_colours=('di=38;5;38' 'ln=36' 'ex=32' 'so=35' 'pi=33' 'bd=33' 'cd=33')

  # Colour completions and dim descriptions (e.g. 'add  -- add file contents')
  zstyle ':completion:*' list-colors $list_colours '=(#b)(*[^ ])( #-- *)=0=36=38;5;244'
  zstyle :compinstall filename "$PWD"
  zstyle ':completion:*' menu select

  # Colour descriptions, messages, and warnings
  zstyle ':completion:*:*:*:*:descriptions' format '%F{yellow}%B%d%b%f'
  zstyle ':completion:*:*:*:*:messages'     format '%F{purple}%B%d%b%f'
  zstyle ':completion:*:*:*:*:warnings'     format '%F{red}%BNo matches for: %d%b%f'

  # fzf-tab display options
  zstyle ':fzf-tab:*' prefix ''
  zstyle ':fzf-tab:*' show-group none
  zstyle ':completion:*' group-name ''

  unset -f compdef 2>/dev/null
  autoload -Uz compinit

  # Rescan fpath for new completions at most once every 24 hours
  local zwc_file="${ZDOTDIR:-$HOME}/.zcompdump"
  if [[ -n "$zwc_file"(#qN.mh-24) ]]; then
    compinit -C -d "$zwc_file"
  else
    compinit -d "$zwc_file"
  fi
  if [[ ! -f "${zwc_file}.zwc" || "$zwc_file" -nt "${zwc_file}.zwc" ]]; then
    zcompile -UR "$zwc_file" 2>/dev/null
  fi

  # Replay queued compdefs
  local cmd
  for cmd in "${_comp_def_queue[@]}"; do
    eval "compdef $cmd"
  done
  unset _comp_def_queue
}


# ==============================================================================
# Lifecycle Hooks
# ==============================================================================

# Called before any modules are sourced.
zsh_pre_init() {
  # Stub compdef to queue completion registrations until compinit loads
  typeset -ga _comp_def_queue
  compdef() {
    _comp_def_queue+=("${(j: :)${(q)@}}")
  }

  # Enter tmux early before full PATH initialization when opt-in flag exists
  if [[ -e "$HOME/.execute-tmux-on-init" ]]; then
    if [[ -x "/opt/homebrew/bin/tmux" ]]; then
      start_tmux "/opt/homebrew/bin/tmux"
    elif (( $+commands[tmux] )); then
      start_tmux "$commands[tmux]"
    fi
  fi
}

# Called after synchronous modules are sourced.
zsh_post_init() {
  (( $+functions[_zsh_refresh_completion_caches] )) && _zsh_on_idle _zsh_refresh_completion_caches
  (( $+functions[_zsh_check_stale_loader] ))        && _zsh_on_idle _zsh_check_stale_loader
}


# ==============================================================================
# Tmux Auto-Attach Helpers
# ==============================================================================

start_tmux() {
  [[ -n "$TMUX" ]] && return 0
  [[ "$TERM_PROGRAM" == "vscode" || "$TERMINAL_EMULATOR" == "JetBrains-JediTerm" ]] && return 0

  "$1" new-session -s "$(gen_cvcv)"

  [[ -e "$HOME/.kill-session-on-tmux-exit" ]] && exit
}

gen_cvcv() {
  local -a vowels=(A E I O U)
  local -a consonants=(B C D F G H J K L M N P Q R S T V W X Y Z)

  local c1=${consonants[$(( RANDOM % ${#consonants} + 1 ))]}
  local v1=${vowels[$(( RANDOM % ${#vowels} + 1 ))]}
  local c2=${consonants[$(( RANDOM % ${#consonants} + 1 ))]}
  local v2=${vowels[$(( RANDOM % ${#vowels} + 1 ))]}

  print -r -- "${c1}${v1}${c2}${v2}"
}
