# ==============================================================================
# Dotfiles CLI
# ==============================================================================

dotfiles() {
  setopt local_options extended_glob

  local repo_dir="$HOME/dotfiles"
  local custom_dir="$repo_dir/custom"
  local modules_dir="$custom_dir/modules"
  local static_loader="${STATIC_LOADER:-$HOME/.zsh_static_loader.zsh}"
  local static_defer="${STATIC_LOADER_DEFER:-$HOME/.zsh_static_loader_defer.zsh}"

  local flag_quarantine="${ZSH_COMPILER_QUARANTINE_FLAG:-$HOME/.quarantine_broken_zsh_modules}"
  local flag_eager="${EAGERLY_INIT_DOTFILES:-$HOME/.eagerly_init_zsh_static_loader}"
  local flag_tmux="$HOME/.execute-tmux-on-init"
  local flag_tmux_exit="$HOME/.kill-session-on-tmux-exit"
  local flag_silence_crypt="$HOME/.silence-git-crypt-warnings"

  local log_error="${ZSH_COMPILER_ERROR_LOG:-$HOME/.zsh_loader_error.log}"
  local log_last_error="${ZSH_COMPILER_LAST_ERROR_LOG:-$HOME/.zsh_loader_last_error.log}"
  local log_quarantine="${ZSH_COMPILER_QUARANTINE_LOG:-$HOME/.zsh_loader_quarantine.log}"
  local active_quarantine="${ZSH_COMPILER_QUARANTINE_ACTIVE:-$HOME/.zsh_loader_quarantined.list}"
  local log_regen="$HOME/.zsh_loader_regen.log"

  # --- Helpers ---

  local _df_usage() {
    print -r -- "[dotfiles] usage: dotfiles <command> [args]"
    print -r -- ""
    print -r -- "commands:"
    print -r -- "  status                              overview of cache, flags, errors, and repo state"
    print -r -- "  reload [--rebuild]                  reload shell (optionally rebuild cache first)"
    print -r -- "  sync [--quarantine|--strict]        rebuild static loader synchronously now"
    print -r -- "  errors [--all|--clear]              inspect current session/latest error or recent history"
    print -r -- "  compiler <subcommand>               manage loader compiler (rebuild, quarantine, eager, clean, quarantined)"
    print -r -- "  startup <feature> [enable|disable]  toggle startup features (tmux, tmux-exit, git-crypt-warnings)"
    print -r -- "  bench [--runs N]                    benchmark zsh startup latency"
    print -r -- "  profile                             profile zsh startup with zprof"
    print -r -- "  edit [module]                       open dotfiles or a specific module in \$EDITOR"
    print -r -- "  cd                                  change directory into ~/dotfiles"
  }

  local _df_flag_state() {
    local flag_file="$1" invert="${2:-0}"
    if (( invert )); then
      [[ -e "$flag_file" ]] && print -r -- "disabled" || print -r -- "enabled"
    else
      [[ -e "$flag_file" ]] && print -r -- "enabled" || print -r -- "disabled"
    fi
  }

  local _df_toggle_flag() {
    local label="$1" flag_file="$2" action="${3:-status}" invert="${4:-0}"
    case "$action" in
      enable|on)
        if (( invert )); then rm -f "$flag_file"; else touch "$flag_file"; fi
        print -r -- "[dotfiles] $label: enabled"
        ;;
      disable|off)
        if (( invert )); then touch "$flag_file"; else rm -f "$flag_file"; fi
        print -r -- "[dotfiles] $label: disabled"
        ;;
      status)
        print -r -- "[dotfiles] $label: $(_df_flag_state "$flag_file" "$invert")"
        ;;
      *)
        print -u2 -r -- "[dotfiles] usage: ... <enable|disable|status>"
        return 1
        ;;
    esac
  }

  local _df_rebuild() {
    PATH_TO_SCRIPT="$custom_dir/init.zsh"
    MODULES_DIR="$modules_dir"
    STATIC_LOADER="$static_loader"
    STATIC_LOADER_DEFER="$static_defer"
    source "$custom_dir/hooks.zsh"
    source "$custom_dir/compiler.zsh"
    if generate_static_loader "$@"; then
      typeset -g _ZSH_LOADER_SESSION_FAILED=0
      print -r -- "[dotfiles] cache rebuilt — run 'dotfiles reload' to apply"
      return 0
    fi
    typeset -g _ZSH_LOADER_SESSION_FAILED=1
    return 1
  }

  # --- Subcommand Dispatch ---

  local cmd="${1:-status}"
  (( $# )) && shift

  case "$cmd" in
    -h|--help|help)
      _df_usage
      ;;

    status)
      local stale_count=0
      if (( $+functions[_zsh_find_stale_sources] )); then
        local -a reply=()
        _zsh_find_stale_sources
        stale_count=${#reply}
      fi

      local loader_state="missing"
      if [[ -f "$static_loader" ]]; then
        (( stale_count > 0 )) && loader_state="stale ($stale_count changed)" || loader_state="up-to-date"
      fi

      local err_state="none"
      if (( ${_ZSH_LOADER_SESSION_FAILED:-0} )); then
        err_state="FAILED in this session (run 'dotfiles errors')"
      elif [[ -s "$log_last_error" ]]; then
        err_state="last build failed (run 'dotfiles errors')"
      fi

      local q_count=0
      [[ -s "$active_quarantine" ]] && q_count=${#${(f)"$(<"$active_quarantine")"}}

      print -r -- "[dotfiles] status"
      print -r -- "  loader        : $loader_state"
      print -r -- "  errors        : $err_state"
      print -r -- "  quarantined   : $q_count module(s)"
      print -r -- ""
      print -r -- "  compiler:"
      print -r -- "    quarantine  : $(_df_flag_state "$flag_quarantine")"
      print -r -- "    eager       : $(_df_flag_state "$flag_eager")"
      print -r -- ""
      print -r -- "  startup:"
      print -r -- "    tmux        : $(_df_flag_state "$flag_tmux")"
      print -r -- "    tmux-exit   : $(_df_flag_state "$flag_tmux_exit")"
      print -r -- "    git-crypt   : $(_df_flag_state "$flag_silence_crypt" 1) (warnings)"

      if [[ -d "$repo_dir/.git" ]] && (( $+commands[git] )); then
        local branch="$(git -C "$repo_dir" rev-parse --abbrev-ref HEAD 2>/dev/null)"
        local dirty="$(git -C "$repo_dir" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
        print -r -- ""
        print -r -- "  repo          : $branch (${dirty} modified)"
      fi
      ;;

    reload)
      if [[ "${1:-}" == "--rebuild" || "${1:-}" == "-r" ]]; then
        shift
        _df_rebuild "$@" || return 1
      fi
      exec zsh
      ;;

    sync)
      _df_rebuild "$@"
      ;;

    errors)
      case "${1:-}" in
        -a|--all)
          if [[ -s "$log_error" ]]; then
            tail -n 80 "$log_error"
          else
            print -r -- "[dotfiles] no recorded compiler errors."
          fi
          ;;
        -c|--clear|clear)
          rm -f "$log_last_error" "$log_error" "$log_quarantine"
          typeset -g _ZSH_LOADER_SESSION_FAILED=0
          print -r -- "[dotfiles] cleared error logs."
          ;;
        ""|--last)
          if [[ -s "$log_last_error" ]]; then
            if (( ${_ZSH_LOADER_SESSION_FAILED:-0} )); then
              print -r -- "[dotfiles] error from current session:"
            else
              print -r -- "[dotfiles] error from last failed build:"
            fi
            print -r -- ""
            cat "$log_last_error"
          else
            print -r -- "[dotfiles] no active build errors."
            if [[ -s "$log_error" ]]; then
              print -r -- "[dotfiles] run 'dotfiles errors --all' to view historical errors."
            fi
          fi
          ;;
        *)
          print -u2 -r -- "[dotfiles] usage: dotfiles errors [--all|--clear]"
          return 1
          ;;
      esac
      ;;

    compiler)
      local sub="${1:-}"
      (( $# )) && shift
      case "$sub" in
        rebuild|sync)
          _df_rebuild "$@"
          ;;
        quarantine)
          _df_toggle_flag "compiler quarantine" "$flag_quarantine" "${1:-status}"
          ;;
        eager)
          _df_toggle_flag "compiler eager sync" "$flag_eager" "${1:-status}"
          ;;
        quarantined)
          if [[ -s "$active_quarantine" ]]; then
            print -r -- "[dotfiles] actively quarantined modules:"
            local f
            while IFS= read -r f; do
              print -r -- "  - $f"
            done < "$active_quarantine"
          else
            print -r -- "[dotfiles] no modules are currently quarantined."
          fi
          ;;
        clean)
          rm -f "$static_loader" "${static_loader}.zwc" "$static_defer" "${static_defer}.zwc"
          if [[ "${1:-}" == "--all" || "${1:-}" == "-a" ]]; then
            rm -rf "${ZSH_EVALCACHE_DIR:-$HOME/.cache/.zsh-evalcache}" \
                   "${ZSH_FPATH_CACHE_DIR:-$HOME/.cache/zsh-fpath}" \
                   "${ZDOTDIR:-$HOME}/.zcompdump" "${ZDOTDIR:-$HOME}/.zcompdump.zwc"
            print -r -- "[dotfiles] cleared loader, eval, fpath, and completion caches."
          else
            print -r -- "[dotfiles] cleared static loader cache."
          fi
          _df_rebuild
          ;;
        logs)
          [[ -s "$log_regen" ]] && tail -n 30 "$log_regen" || print -r -- "[dotfiles] no regen logs."
          ;;
        *)
          print -u2 -r -- "[dotfiles] usage: dotfiles compiler <rebuild|quarantine|eager|quarantined|clean|logs>"
          return 1
          ;;
      esac
      ;;

    startup)
      local feature="${1:-}"
      (( $# )) && shift
      case "$feature" in
        tmux)
          _df_toggle_flag "startup tmux" "$flag_tmux" "${1:-status}"
          ;;
        tmux-exit)
          _df_toggle_flag "startup tmux-exit" "$flag_tmux_exit" "${1:-status}"
          ;;
        git-crypt-warnings)
          _df_toggle_flag "startup git-crypt-warnings" "$flag_silence_crypt" "${1:-status}" 1
          ;;
        ""|status)
          print -r -- "[dotfiles] startup:"
          print -r -- "  tmux               : $(_df_flag_state "$flag_tmux")"
          print -r -- "  tmux-exit          : $(_df_flag_state "$flag_tmux_exit")"
          print -r -- "  git-crypt-warnings : $(_df_flag_state "$flag_silence_crypt" 1)"
          ;;
        *)
          print -u2 -r -- "[dotfiles] usage: dotfiles startup <tmux|tmux-exit|git-crypt-warnings> [enable|disable|status]"
          return 1
          ;;
      esac
      ;;

    bench)
      (( $+commands[hyperfine] )) || { print -u2 -r -- "[dotfiles] error: hyperfine not installed."; return 1; }
      local runs=40
      [[ "${1:-}" == "--runs" || "${1:-}" == "-r" ]] && runs="${2:-40}"
      hyperfine -N --warmup 10 --runs "$runs" 'zsh -f -i -c exit' 'zsh -i -c exit' 'zsh -l -i -c exit'
      ;;

    profile)
      ZSH_PROFILE=1 zsh -i -c exit
      ;;

    cd)
      builtin cd "$repo_dir"
      ;;

    edit)
      local target="$repo_dir"
      if [[ -n "${1:-}" ]]; then
        if [[ -f "$modules_dir/$1" ]]; then
          target="$modules_dir/$1"
        elif [[ -f "$repo_dir/$1" ]]; then
          target="$repo_dir/$1"
        else
          print -u2 -r -- "[dotfiles] file not found: $1"
          return 1
        fi
      fi
      "${EDITOR:-nvim}" "$target"
      ;;

    *)
      print -u2 -r -- "[dotfiles] unknown command: $cmd"
      _df_usage >&2
      return 1
      ;;
  esac
}


# ==============================================================================
# Completions
# ==============================================================================

_dotfiles() {
  setopt local_options extended_glob
  local -a subcommands compiler_cmds startup_features toggle_actions

  subcommands=(
    'status:Show cache, flags, errors, and repo state'
    'reload:Reload zsh session (apply rebuilt cache)'
    'sync:Rebuild static loader synchronously now'
    'errors:Inspect current failure or recent error history'
    'compiler:Manage loader compiler settings and caches'
    'startup:Toggle shell startup behaviors'
    'bench:Benchmark zsh startup latency with hyperfine'
    'profile:Profile zsh startup with zprof'
    'edit:Open dotfiles or a module in $EDITOR'
    'cd:Change directory to ~/dotfiles'
  )

  compiler_cmds=(
    'rebuild:Rebuild the static loader now'
    'quarantine:Toggle quarantining of broken modules'
    'eager:Toggle synchronous rebuild on startup'
    'quarantined:List currently quarantined modules'
    'clean:Clear compiled caches and rebuild'
    'logs:Show recent cache regeneration logs'
  )

  startup_features=(
    'tmux:Auto-attach tmux on shell startup'
    'tmux-exit:Close terminal when tmux exits'
    'git-crypt-warnings:Show git-crypt warnings on startup'
    'status:Show all startup feature states'
  )

  toggle_actions=(
    'enable:Enable feature'
    'disable:Disable feature'
    'status:Show current state'
  )

  _arguments -C \
    '1: :->cmd' \
    '*:: :->args'

  case "$state" in
    cmd)
      _describe -t commands 'dotfiles command' subcommands
      ;;
    args)
      case "$line[1]" in
        reload)
          _arguments '(--rebuild -r)'{--rebuild,-r}'[Rebuild static loader before reloading]'
          ;;
        sync)
          _arguments \
            '--quarantine[Isolate broken modules instead of aborting]' \
            '--strict[Abort and preserve previous cache on any error]'
          ;;
        errors)
          _arguments \
            '(-a --all)'{-a,--all}'[Show full recent error history]' \
            '(-c --clear)'{-c,--clear}'[Clear error and quarantine logs]'
          ;;
        bench)
          _arguments '(-r --runs)'{-r,--runs}'[Number of benchmark runs]:runs:(20 40 100 150)'
          ;;
        edit)
          local -a mods=("$HOME/dotfiles/custom/modules"/(dependencies|public|private|goog)/**/*.zsh~*/(.pixi|.build|.git|.pytest_cache|node_modules)/*(N.))
          mods=("${mods[@]#$HOME/dotfiles/custom/modules/}")
          local expl
          _wanted modules expl 'module' compadd -a mods
          ;;
        compiler)
          if (( CURRENT == 2 )); then
            _describe -t compiler-commands 'compiler command' compiler_cmds
          else
            case "$line[2]" in
              quarantine|eager)
                (( CURRENT == 3 )) && _describe -t actions 'action' toggle_actions
                ;;
              rebuild|sync)
                _arguments \
                  '--quarantine[Isolate broken modules instead of aborting]' \
                  '--strict[Abort and preserve previous cache on any error]'
                ;;
              clean)
                _arguments '(-a --all)'{-a,--all}'[Also clear evalcache, fpath cache, and zcompdump]'
                ;;
            esac
          fi
          ;;
        startup)
          if (( CURRENT == 2 )); then
            _describe -t features 'startup feature' startup_features
          elif (( CURRENT == 3 )) && [[ "$line[2]" != "status" ]]; then
            _describe -t actions 'action' toggle_actions
          fi
          ;;
      esac
      ;;
  esac
}

compdef _dotfiles dotfiles
