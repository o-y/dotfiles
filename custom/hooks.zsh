_load_compinit() {
    setopt local_options extended_glob

    zstyle ':completion:*' completer _expand _complete _ignored _correct _approximate
    # Colour the completion lists, LS_COLORS isn't set on every platform
    # (e.g. macOS), in which case fall back to a palette of our own.
    local -a list_colours=(${(s.:.)LS_COLORS})
    (( $#list_colours )) || list_colours=('di=38;5;38' 'ln=36' 'ex=32' 'so=35' 'pi=33' 'bd=33' 'cd=33')

    # Where a completion has a description (e.g. 'add  -- add file contents
    # to index'), colour the completion and dim its description.
    zstyle ':completion:*' list-colors $list_colours '=(#b)(*[^ ])( #-- *)=0=36=38;5;244'
    zstyle :compinstall filename "$PWD"
    zstyle ':completion:*' menu select
    zstyle ':completion:*' list-cols 1 

    # Colour descriptions, messages, warnings, etc.
    zstyle ':completion:*:*:*:*:descriptions' format '%F{yellow}%B%d%b%f'
    zstyle ':completion:*:*:*:*:messages' format '%F{purple}%B%d%b%f'
    zstyle ':completion:*:*:*:*:warnings' format '%F{red}%BNo matches for: %d%b%f'

    # Remove the prefix . whilst in fzf-tab
    zstyle ':fzf-tab:*' prefix ''

    # Remove the header if in fzf-tab.
    zstyle ':fzf-tab:*' show-group none

    # Force Zsh to group matches by their tag name
    zstyle ':completion:*' group-name ''

    unset -f compdef
    autoload -Uz compinit

    # 2. Load: only check for new completions once every 24 hours
    local zwc_file="${ZDOTDIR:-$HOME}/.zcompdump"
    if [[ "$zwc_file"(#qN.mh-24) ]]; then
        compinit -C
    else
        compinit
        zcompile "$zwc_file"
    fi

    # 3. Replay: Use the global _comp_def_queue array and load these into the context
    for cmd in "${_comp_def_queue[@]}"; do
        eval "compdef $cmd"
    done
    unset _comp_def_queue
}

###
### HOOK: Called before any modules are sourced
###
zsh_pre_init() {
    # 1. Cache: stub compdef to queue completion requests until compinit is loaded
    typeset -ga _comp_def_queue
    compdef() { 
      _comp_def_queue+=("${(j: :)${(q)@}}")
    }

    ###
    ### Execute Tmux
    ###
    ### In the interest of entering tmux in the fast path, we attempt
    ### to extract the binary location, as we haven't yet sourced the
    ### modules which add cargo, brew, etc to the $PATH.
    ###
    if [[ -e "$HOME/.execute-tmux-on-init" ]]; then
        if [ -e "/opt/homebrew/bin/tmux" ]; then
            start_tmux "/opt/homebrew/bin/tmux"
        elif type tmux &> /dev/null; then
            start_tmux "tmux"
        fi
    fi
}

###
### HOOK: Called after modules are sourced
###
zsh_post_init() {
    _load_compinit
}

start_tmux() {
    if [[ ! -z "$TMUX" ]]; then
        return 0
    fi

    if [[ $TERM_PROGRAM == "vscode" || $TERMINAL_EMULATOR == "JetBrains-JediTerm" ]]; then
        return 0
    fi

    "$1" new-session -s $(gen_cvcv)

    if [[ -e "$HOME/.kill-session-on-tmux-exit" ]]; then
        exit
    fi
}

gen_cvcv() {
  local vowels=(A E I O U)
  local consonants=(B C D F G H J K L M N P Q R S T V W X Y Z)

  local c1=${consonants[$(( $RANDOM % ${#consonants[@]} ))]}
  local v1=${vowels[$(( $RANDOM % ${#vowels[@]} ))]}
  local c2=${consonants[$(( $RANDOM % ${#consonants[@]} ))]}
  local v2=${vowels[$(( $RANDOM % ${#vowels[@]} ))]}

  echo "${c1}${v1}${c2}${v2}"
}