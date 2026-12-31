# ==============================================================================
# Dotfiles CLI
# ==============================================================================

dotfiles() {
  setopt local_options extended_glob

  local repo_dir="${${_DOTFILES_INIT_SCRIPT:+${_DOTFILES_INIT_SCRIPT:A:h:h}}:-$HOME/dotfiles}"
  local custom_dir="$repo_dir/custom"
  local modules_dir="$custom_dir/modules"
  local static_loader="${STATIC_LOADER:-$HOME/.zsh_static_loader.zsh}"
  local static_defer="${STATIC_LOADER_DEFER:-$HOME/.zsh_static_loader_defer.zsh}"

  local flag_quarantine="${ZSH_COMPILER_QUARANTINE_FLAG:-$HOME/.quarantine_broken_zsh_modules}"
  local flag_eager="${EAGERLY_INIT_DOTFILES:-$HOME/.eagerly_init_zsh_static_loader}"
  local flag_watcher="${WATCHER_ENABLED_FLAG:-$HOME/.zsh_watcher_enabled}"
  local flag_tmux="$HOME/.execute-tmux-on-init"
  local flag_tmux_exit="$HOME/.kill-session-on-tmux-exit"
  local flag_homescreen="${TMUX_HOMESCREEN_FLAG:-$HOME/.tmux-homescreen}"
  local flag_silence_crypt="$HOME/.silence-git-crypt-warnings"

  local log_error="${ZSH_COMPILER_ERROR_LOG:-$HOME/.zsh_loader_error.log}"
  local log_last_error="${ZSH_COMPILER_LAST_ERROR_LOG:-$HOME/.zsh_loader_last_error.log}"
  local log_quarantine="${ZSH_COMPILER_QUARANTINE_LOG:-$HOME/.zsh_loader_quarantine.log}"
  local active_quarantine="${ZSH_COMPILER_QUARANTINE_ACTIVE:-$HOME/.zsh_loader_quarantined.list}"
  local log_regen="$HOME/.zsh_loader_regen.log"

  local runtime_dir="${DOTFILES_RUNTIME_DIR:-${XDG_RUNTIME_DIR:+${XDG_RUNTIME_DIR%/}/dotfiles}}"
  : "${runtime_dir:=/tmp/dotfiles-${UID}}"
  [[ "$runtime_dir" != "/" ]] && runtime_dir="${runtime_dir%/}"
  local watcher_log="${ZSH_WATCHER_LOG:-$HOME/.zsh_loader_watcher.log}"
  local watcher_lock_file="${runtime_dir}/watch.lock"
  local watcher_pid_file="${runtime_dir}/watch.pid"
  local watcher_ready_file="${runtime_dir}/watch.ready"

  # --- Helpers (cleaned up via `always` block) ---

  _df_sleep_50ms() {
    if zmodload -F zsh/zselect b:zselect 2>/dev/null; then
      zselect -t 5 || true
    else
      sleep 0.05
    fi
  }

  _df_usage() {
    print -r -- "[dotfiles] usage: dotfiles <command> [args]"
    print -r -- ""
    print -r -- "commands:"
    print -r -- "  status                              overview of cache, flags, errors, and repo state"
    print -r -- "  reload [--rebuild]                  reload shell (optionally rebuild cache first)"
    print -r -- "  sync [--quarantine|--strict]        rebuild static loader synchronously now"
    print -r -- "  errors [--all|--clear]              inspect current session/latest error or recent history"
    print -r -- "  compiler <subcommand>               manage loader compiler (rebuild, quarantine, eager, clean, quarantined)"
    print -r -- "  watcher <subcommand>                manage pure-zsh cache watcher (enable, disable, status, restart, logs)"
    print -r -- "  startup <feature> [enable|disable]  toggle startup features (tmux, tmux-exit, homescreen, git-crypt-warnings)"
    print -r -- "  bench [--runs N]                    benchmark zsh startup latency"
    print -r -- "  profile                             profile zsh startup with zprof"
    print -r -- "  edit [module]                       open dotfiles or a specific module in \$EDITOR"
    print -r -- "  cd                                  change directory into dotfiles repo"
  }

  _df_flag_state() {
    local flag_file="$1" invert="${2:-0}"
    if (( invert )); then
      [[ -e "$flag_file" ]] && print -r -- "disabled" || print -r -- "enabled"
    else
      [[ -e "$flag_file" ]] && print -r -- "enabled" || print -r -- "disabled"
    fi
  }

  _df_toggle_flag() {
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

  _df_sync_ghostty_tmux_close() {
    local ghostty_cfg_dir="${XDG_CONFIG_HOME:-$HOME/.config}/ghostty"
    local src="$repo_dir/packages/ghostty/overrides/tmux-close.ghostty"
    [[ -d "$ghostty_cfg_dir" && -f "$src" ]] || return 0
    local target_dir="$ghostty_cfg_dir/overrides"
    local link="$target_dir/tmux-close.ghostty"
    if [[ -e "$flag_tmux" ]]; then
      mkdir -p "$target_dir" 2>/dev/null || return 0
      if (( $+commands[stow] )); then
        stow --restow overrides --dir="$repo_dir/packages/ghostty" --target="$target_dir" 2>/dev/null || \
          ln -sfn "$src" "$link"
      else
        ln -sfn "$src" "$link"
      fi
    else
      rm -f "$link"
    fi
  }

  _df_rebuild() {
    if (
      MODULES_DIR="$modules_dir"
      STATIC_LOADER="$static_loader"
      STATIC_LOADER_DEFER="$static_defer"
      DOTFILES_RUNTIME_DIR="$runtime_dir"
      source "$custom_dir/compiler.zsh" &&
      generate_static_loader "$@"
    ); then
      typeset -g _ZSH_LOADER_SESSION_FAILED=0
      print -r -- "[dotfiles] cache rebuilt — run 'dotfiles reload' to apply"
      return 0
    fi
    typeset -g _ZSH_LOADER_SESSION_FAILED=1
    return 1
  }

  _df_watcher_alive() {
    [[ ! -L "$runtime_dir" && -d "$runtime_dir" && -O "$runtime_dir" ]] || return 1
    [[ ! -L "$watcher_lock_file" && -f "$watcher_lock_file" && -w "$watcher_lock_file" && -O "$watcher_lock_file" ]] || return 1
    if zmodload -F zsh/system b:zsystem 2>/dev/null; then
      local probe_fd="" rc=0
      zsystem flock -t 0.001 -f probe_fd "$watcher_lock_file" 2>/dev/null || rc=$?
      if (( rc == 0 )); then
        zsystem flock -u "$probe_fd" 2>/dev/null
        return 1
      fi
      (( rc == 2 ))
      return $?
    fi
    local pid=""
    [[ -r "$watcher_pid_file" ]] && pid="$(<"$watcher_pid_file")"
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
  }

  _df_watcher_pid() {
    _df_watcher_alive || return 1
    local pid=""
    [[ -r "$watcher_pid_file" ]] && pid="$(<"$watcher_pid_file")"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      print -r -- "$pid"
      return 0
    fi
    return 1
  }

  _df_watcher_state() {
    local pid
    if pid="$(_df_watcher_pid)"; then
      if [[ -f "$watcher_ready_file" ]]; then
        print -r -- "running (pid $pid, ready)"
      else
        print -r -- "running (pid $pid, syncing)"
      fi
    elif [[ -f "$flag_watcher" ]]; then
      print -r -- "enabled (stopped)"
    else
      print -r -- "disabled"
    fi
  }

  _df_watcher_stop_proc() {
    local pid
    if pid="$(_df_watcher_pid)"; then
      kill -TERM "$pid" 2>/dev/null
      local i=0
      while (( i < 20 )) && kill -0 "$pid" 2>/dev/null; do
        _df_sleep_50ms
        (( ++i ))
      done
      # Escalate if an in-flight rebuild delayed SIGTERM handling past 1s
      if kill -0 "$pid" 2>/dev/null; then
        kill -KILL "$pid" 2>/dev/null
        i=0
        while (( i < 10 )) && kill -0 "$pid" 2>/dev/null; do
          _df_sleep_50ms
          (( ++i ))
        done
      fi
    fi
    [[ ! -L "$runtime_dir" && -d "$runtime_dir" && -O "$runtime_dir" ]] \
      && rm -f "$watcher_ready_file" "$watcher_pid_file"
  }

  _df_watcher_enable() {
    if [[ ! -r "$custom_dir/compiler.zsh" ]]; then
      print -u2 -r -- "[dotfiles] compiler not found: $custom_dir/compiler.zsh"
      return 1
    fi
    touch "$flag_watcher"
    _df_watcher_stop_proc

    DOTFILES_RUNTIME_DIR="$runtime_dir" \
      zsh -f -c 'source "$1/compiler.zsh" && watch_static_loader "$1"' \
      dotfiles-watch "$custom_dir" </dev/null >/dev/null 2>&1 &!

    local i=0
    while (( i < 40 )); do
      [[ -f "$watcher_ready_file" ]] && break
      _df_sleep_50ms
      (( ++i ))
    done
    print -r -- "[dotfiles] watcher: $(_df_watcher_state)"
  }

  _df_watcher_disable() {
    rm -f "$flag_watcher"
    _df_watcher_stop_proc
    print -r -- "[dotfiles] watcher: disabled"
  }

  # --- Subcommand Dispatch ---

  local cmd="${1:-status}"
  (( $# )) && shift

  {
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

        local -a q_lines=()
        [[ -s "$active_quarantine" ]] && q_lines=("${(@f)$(<"$active_quarantine")}")
        local q_count=${#q_lines}

        print -r -- "[dotfiles] status"
        print -r -- "  loader        : $loader_state"
        print -r -- "  errors        : $err_state"
        print -r -- "  quarantined   : $q_count module(s)"
        print -r -- ""
        print -r -- "  compiler:"
        print -r -- "    quarantine  : $(_df_flag_state "$flag_quarantine")"
        print -r -- "    eager       : $(_df_flag_state "$flag_eager")"
        print -r -- "    watcher     : $(_df_watcher_state)"
        print -r -- ""
        print -r -- "  startup:"
        print -r -- "    tmux        : $(_df_flag_state "$flag_tmux")"
        print -r -- "    tmux-exit   : $(_df_flag_state "$flag_tmux_exit")"
        print -r -- "    homescreen  : $(_df_flag_state "$flag_homescreen")"
        print -r -- "    git-crypt   : $(_df_flag_state "$flag_silence_crypt" 1) (warnings)"

        if [[ -e "$repo_dir/.git" ]] && (( $+commands[git] )); then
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
        elif (( $# )); then
          print -u2 -r -- "[dotfiles] usage: dotfiles reload [--rebuild [--quarantine|--strict]]"
          return 1
        fi
        if [[ -o login ]]; then
          exec zsh -l
        else
          exec zsh
        fi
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
            local action="${1:-status}"
            _df_toggle_flag "compiler eager sync" "$flag_eager" "$action" || return 1
            if [[ "$action" == (enable|on) ]] && ! _df_watcher_alive; then
              _df_watcher_enable
            fi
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
            rm -f "$static_loader" "${static_loader}.zwc" \
                  "$static_defer" "${static_defer}.zwc" \
                  "$HOME/.zsh_darwin_paths.zsh" "$HOME/.zsh_darwin_paths.zsh.zwc"
            if [[ "${1:-}" == "--all" || "${1:-}" == "-a" ]]; then
              local alt_dump="${_comp_dumpfile:-${XDG_CACHE_HOME:-$HOME/.cache}/zsh/compdump}"
              rm -rf "${ZSH_EVALCACHE_DIR:-$HOME/.cache/.zsh-evalcache}" \
                     "${ZSH_FPATH_CACHE_DIR:-$HOME/.cache/zsh-fpath}" \
                     "${ZDOTDIR:-$HOME}/.zcompdump" "${ZDOTDIR:-$HOME}/.zcompdump.zwc" \
                     "$alt_dump" "${alt_dump}.zwc"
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

      watcher)
        local sub="${1:-status}"
        case "$sub" in
          enable|on|start|restart)
            _df_watcher_enable
            ;;
          disable|off|stop)
            _df_watcher_disable
            ;;
          status)
            print -r -- "[dotfiles] watcher: $(_df_watcher_state)"
            ;;
          logs)
            [[ -s "$watcher_log" ]] && tail -n 40 "$watcher_log" || print -r -- "[dotfiles] no watcher logs."
            ;;
          *)
            print -u2 -r -- "[dotfiles] usage: dotfiles watcher <enable|disable|status|restart|logs>"
            return 1
            ;;
        esac
        ;;

      startup)
        local feature="${1:-}"
        (( $# )) && shift
        case "$feature" in
          tmux)
            local action="${1:-status}"
            _df_toggle_flag "startup tmux" "$flag_tmux" "$action" || return 1
            if [[ "$action" == (enable|on|disable|off) ]]; then
              _df_sync_ghostty_tmux_close
            fi
            ;;
          tmux-exit)
            _df_toggle_flag "startup tmux-exit" "$flag_tmux_exit" "${1:-status}"
            ;;
          homescreen)
            _df_toggle_flag "startup homescreen" "$flag_homescreen" "${1:-status}"
            ;;
          git-crypt-warnings)
            _df_toggle_flag "startup git-crypt-warnings" "$flag_silence_crypt" "${1:-status}" 1
            ;;
          ""|status)
            print -r -- "[dotfiles] startup:"
            print -r -- "  tmux               : $(_df_flag_state "$flag_tmux")"
            print -r -- "  tmux-exit          : $(_df_flag_state "$flag_tmux_exit")"
            print -r -- "  homescreen         : $(_df_flag_state "$flag_homescreen")"
            print -r -- "  git-crypt-warnings : $(_df_flag_state "$flag_silence_crypt" 1)"
            ;;
          *)
            print -u2 -r -- "[dotfiles] usage: dotfiles startup <tmux|tmux-exit|homescreen|git-crypt-warnings> [enable|disable|status]"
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
        local -a ed=(${(@Q)${(z)${EDITOR:-nvim}}})
        "${ed[@]}" "$target"
        ;;

      *)
        print -u2 -r -- "[dotfiles] unknown command: $cmd"
        _df_usage >&2
        return 1
        ;;
    esac
  } always {
    unfunction _df_sleep_50ms _df_usage _df_flag_state _df_toggle_flag \
               _df_sync_ghostty_tmux_close _df_rebuild _df_watcher_alive _df_watcher_pid _df_watcher_state \
               _df_watcher_stop_proc _df_watcher_enable _df_watcher_disable 2>/dev/null
  }
}


# ==============================================================================
# Completions
# ==============================================================================

_dotfiles() {
  setopt local_options extended_glob
  local context state state_descr
  local -a line subcommands compiler_cmds watcher_cmds startup_features toggle_actions
  local -A opt_args

  local repo_dir="${${_DOTFILES_INIT_SCRIPT:+${_DOTFILES_INIT_SCRIPT:A:h:h}}:-$HOME/dotfiles}"

  subcommands=(
    'status:Show cache, flags, errors, and repo state'
    'reload:Reload zsh session (apply rebuilt cache)'
    'sync:Rebuild static loader synchronously now'
    'errors:Inspect current failure or recent error history'
    'compiler:Manage loader compiler settings and caches'
    'watcher:Manage pure-zsh background cache watcher'
    'startup:Toggle shell startup behaviors'
    'bench:Benchmark zsh startup latency with hyperfine'
    'profile:Profile zsh startup with zprof'
    'edit:Open dotfiles or a module in $EDITOR'
    'cd:Change directory to dotfiles repo'
  )

  compiler_cmds=(
    'rebuild:Rebuild the static loader now'
    'quarantine:Toggle quarantining of broken modules'
    'eager:Toggle synchronous rebuild on startup'
    'quarantined:List currently quarantined modules'
    'clean:Clear compiled caches and rebuild'
    'logs:Show recent cache regeneration logs'
  )

  watcher_cmds=(
    'enable:Enable and start the pure-zsh background cache watcher'
    'disable:Stop and disable the background cache watcher'
    'status:Show watcher running and ready state'
    'restart:Restart the background cache watcher'
    'logs:Show recent watcher logs'
  )

  startup_features=(
    'tmux:Auto-attach tmux on shell startup'
    'tmux-exit:Close terminal when tmux exits'
    'homescreen:Show the animated homescreen after closing the last pane'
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
          local prune='(^(.pixi|.build|.git|.pytest_cache|node_modules|__pycache__)/)#'
          local -a mods=("$repo_dir/custom/modules"/(dependencies|public|private|goog)/${~prune}*.zsh(N-.))
          mods=("${mods[@]#$repo_dir/custom/modules/}")
          local expl
          _wanted modules expl 'module' compadd -a mods
          ;;
        watcher)
          (( CURRENT == 2 )) && _describe -t watcher-commands 'watcher command' watcher_cmds
          ;;
        compiler)
          if (( CURRENT == 2 )); then
            _describe -t compiler-commands 'compiler command' compiler_cmds
          else
            local sub="$words[2]"
            shift words
            (( CURRENT-- ))
            case "$sub" in
              quarantine|eager)
                (( CURRENT == 2 )) && _describe -t actions 'action' toggle_actions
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

if (( $+functions[compdef] )); then
  compdef _dotfiles dotfiles
fi
