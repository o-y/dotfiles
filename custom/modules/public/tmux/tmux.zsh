# ==============================================================================
# tm — Tmux Session Manager (Persisted & Ephemeral Workbenches)
# ==============================================================================

tm() {
  emulate -L zsh
  setopt extended_glob pipe_fail

  (( $+commands[tmux] )) || { print -u2 -r -- "[tm] error: tmux is not installed."; return 1; }

  local custom_dir="${${_DOTFILES_INIT_SCRIPT:+${_DOTFILES_INIT_SCRIPT:h}}:-$HOME/dotfiles/custom}"
  local ctl="${custom_dir}/modules/public/tmux/scripts/session-ctl.zsh"
  local primary="${${TMUX_PRIMARY_SESSION:-home}:l}"
  local -i grace_limit="${TMUX_EPHEMERAL_GRACE_LIMIT:-5}"

  # Standard ANSI terminal palette (inherits the active terminal colour scheme)
  local c_rst="" c_bld="" c_blu="" c_grn="" c_yel="" c_red="" c_mau="" c_mut="" c_dim="" c_txt=""
  if [[ -t 1 ]]; then
    c_rst=$'\e[0m'
    c_bld=$'\e[1m'
    c_blu=$'\e[34m'
    c_grn=$'\e[32m'
    c_yel=$'\e[33m'
    c_red=$'\e[31m'
    c_mau=$'\e[35m'
    c_mut=$'\e[37m'
    c_dim=$'\e[90m'
    c_txt=$'\e[39m'
  fi

  # --- Helpers (cleaned up via `always` block) ---

  _tm_usage() {
    print -r -- "${c_bld}${c_blu}tm${c_rst} ${c_dim}— tmux session manager${c_rst}"
    print -r -- ""
    print -r -- "${c_mut}usage:${c_rst} tm <command> [args]"
    print -r -- ""
    print -r -- "${c_mut}commands:${c_rst}"
    print -r -- "  ${c_blu}ls${c_rst}                           list persisted and ephemeral sessions (default)"
    print -r -- "  ${c_blu}pick${c_rst}                         open the floating interactive session picker (Ctrl+S)"
    print -r -- "  ${c_blu}home${c_rst}                         show the animated homescreen"
    print -r -- "  ${c_blu}new${c_rst} <name>                   create (persisted) and attach to a session"
    print -r -- "  ${c_blu}attach${c_rst} <name>                attach or switch to an existing session"
    print -r -- "  ${c_blu}persist${c_rst} [name]               promote current session (floating modal if name omitted)"
    print -r -- "  ${c_blu}demote${c_rst} [target]              demote a persisted session back to ephemeral"
    print -r -- "  ${c_blu}reopen${c_rst}                       reopen the most recently closed ephemeral session"
    print -r -- "  ${c_blu}prune${c_rst}                        reap all detached ephemeral sessions immediately"
    print -r -- "  ${c_blu}mv${c_rst} [<target>] <new-name>     rename a session without changing persistence"
    print -r -- "  ${c_blu}kill${c_rst} <target> | -a, --all    kill a session, or kill the tmux server"
    print -r -- "  ${c_blu}logs${c_rst} [-f, --follow] <target> snapshot pane output or stream live"
    print -r -- "  ${c_blu}reload${c_rst}                       reload ~/.tmux.conf"
  }

  _tm_valid_name() {
    local name="$1"
    [[ -n "$name" && ${#name} -le 64 && "$name" =~ '^[a-z0-9][a-z0-9_-]*$' ]]
  }

  _tm_current_session() {
    [[ -n "${TMUX-}" ]] || return 1
    tmux display-message -p '#{session_name}' 2>/dev/null
  }

  _tm_attach_or_switch() {
    local target="$1"
    if [[ -n "${TMUX-}" ]]; then
      tmux switch-client -t "=$target"
    else
      tmux attach-session -t "=$target"
    fi
  }

  _tm_ls() {
    local cur=""
    cur="$(_tm_current_session 2>/dev/null)" || cur=""

    local -a rows_primary=() rows_persisted=() rows_eph_active=() rows_eph_detached=()
    local line name kind wins attached detached_at activity ts
    local -i max_name_len=12

    while IFS=$'\t' read -r name kind wins attached detached_at activity; do
      [[ -n "$name" ]] || continue
      [[ "$kind" == "internal" || "$name" == "__purgatory" ]] && continue
      (( ${#name} > max_name_len )) && max_name_len=${#name}
      if [[ -z "$kind" ]]; then
        [[ "$name" == "$primary" ]] && kind="primary" || kind="persisted"
      fi
      case "$kind" in
        primary)   rows_primary+=("${name}"$'\t'"${wins}"$'\t'"${attached}") ;;
        persisted) rows_persisted+=("${name}"$'\t'"${wins}"$'\t'"${attached}") ;;
        ephemeral)
          if (( ${attached:-0} > 0 )); then
            rows_eph_active+=("${name}"$'\t'"${wins}"$'\t'"${attached}")
          else
            ts="${detached_at:-${activity:-0}}"
            [[ "$ts" == <-> ]] || ts=0
            rows_eph_detached+=("$(printf '%012d\t%s\t%s' "$ts" "$name" "$wins")")
          fi
          ;;
      esac
    done < <(tmux list-sessions -F $'#{session_name}\t#{@session_kind}\t#{session_windows}\t#{session_attached}\t#{@session_detached_at}\t#{session_activity}' 2>/dev/null)

    if (( ${#rows_primary} + ${#rows_persisted} + ${#rows_eph_active} + ${#rows_eph_detached} == 0 )); then
      print -r -- "${c_mut}[tm] no active sessions.${c_rst}"
      return 0
    fi

    local is_tty=0
    [[ -t 1 ]] && is_tty=1

    # Renders a session row with a rounded pill chip on TTYs.
    # chip_style: persisted | ephemeral-active | ephemeral-closed
    _tm_print_row() {
      local icon="$1" chip_style="$2" name="$3" wins="$4" badge="$5"
      local mark=" "
      [[ "$name" == "$cur" ]] && mark="${c_mau}▸${c_rst}"
      local win_label="${wins} win"
      (( wins != 1 )) && win_label="${wins} wins"

      local -i pad=$(( max_name_len - ${#name} ))
      (( pad < 0 )) && pad=0
      local pad_str="${(l:${pad}:: :)}"

      if (( is_tty )); then
        local cap_fg="" chip_bg="" chip_fg=""
        case "$chip_style" in
          persisted)
            cap_fg=$'\e[34m'; chip_bg=$'\e[44m'; chip_fg=$'\e[1;30m'
            ;;
          ephemeral-active)
            cap_fg=$'\e[90m'; chip_bg=$'\e[100m'; chip_fg=$'\e[1;97m'
            ;;
          *)
            cap_fg=$'\e[30m'; chip_bg=$'\e[40m'; chip_fg=$'\e[37m'
            ;;
        esac
        printf ' %s %s%s%s%s %s%s%s%s%s  %s%-7s%s  %s\n' \
          "$mark" \
          "$cap_fg" "$chip_bg" "$chip_fg" "$icon" "$name" "$c_rst" "$cap_fg" "$c_rst" \
          "$pad_str" \
          "$c_dim" "$win_label" "$c_rst" "$badge"
      else
        printf ' %s %s %s%s  %-7s  %s\n' "$mark" "$icon" "$name" "$pad_str" "$win_label" "$badge"
      fi
    }

    local printed_section=0
    local r="" n="" w="" a="" state="" _ts=""

    # Persisted group (primary first, then user-persisted alphabetically)
    if (( ${#rows_primary} + ${#rows_persisted} > 0 )); then
      print -r -- "${c_bld}${c_blu}Persisted${c_rst}"
      for r in "${rows_primary[@]}"; do
        IFS=$'\t' read -r n w a <<< "$r"
        (( a > 0 )) && state="${c_grn}● active${c_rst}" || state="${c_dim}○ detached${c_rst}"
        _tm_print_row "󰋜" "persisted" "$n" "$w" "$state ${c_dim}(primary)${c_rst}"
      done
      for r in "${(o)rows_persisted[@]}"; do
        IFS=$'\t' read -r n w a <<< "$r"
        (( a > 0 )) && state="${c_grn}● active${c_rst}" || state="${c_dim}○ detached${c_rst}"
        _tm_print_row "󰐃" "persisted" "$n" "$w" "$state"
      done
      printed_section=1
    fi

    # Ephemeral group (active first, then detached LRU grace queue newest -> oldest)
    if (( ${#rows_eph_active} + ${#rows_eph_detached} > 0 )); then
      (( printed_section )) && print -r -- ""
      print -r -- "${c_bld}${c_mut}Ephemeral${c_rst} ${c_dim}(grace pool: ${#rows_eph_detached}/${grace_limit})${c_rst}"
      for r in "${(o)rows_eph_active[@]}"; do
        IFS=$'\t' read -r n w a <<< "$r"
        _tm_print_row "󰊠" "ephemeral-active" "$n" "$w" "${c_grn}● active${c_rst}"
      done

      local -a sorted_det=("${(On)rows_eph_detached[@]}")
      local -i idx=0 total_det=${#sorted_det}
      local badge=""
      for r in "${sorted_det[@]}"; do
        (( ++idx ))
        IFS=$'\t' read -r _ts n w <<< "$r"
        if (( grace_limit > 0 && idx >= grace_limit )); then
          badge="${c_yel}󰃢 next to reap${c_rst} ${c_dim}(${idx}/${grace_limit})${c_rst}"
        else
          badge="${c_mut} closed${c_rst} ${c_dim}(${idx}/${grace_limit})${c_rst}"
        fi
        _tm_print_row "󰊠" "ephemeral-closed" "$n" "$w" "$badge"
      done
    fi

    unfunction _tm_print_row 2>/dev/null
  }

  local cmd="${1:-ls}"
  (( $# )) && shift

  {
    case "$cmd" in
      -h|--help|help)
        _tm_usage
        ;;

      ls|list)
        _tm_ls
        ;;

      pick|ui|s|sessions)
        if [[ -n "${TMUX-}" ]]; then
          local cur=""
          cur="$(_tm_current_session 2>/dev/null)" || cur=""
          zsh -f "$ctl" pick-popup "$cur"
        else
          zsh -f "$ctl" pick
        fi
        ;;

      home|homescreen)
        local cur="" tty=""
        if [[ -n "${TMUX-}" ]]; then
          cur="$(_tm_current_session 2>/dev/null)" || cur=""
          tty="$(tmux display-message -p '#{client_tty}' 2>/dev/null)" || tty=""
        fi
        zsh -f "$ctl" homescreen "$cur" "$tty"
        ;;

      new|create)
        local raw="${1-}"
        local target="${raw:l}"
        target="${target// /-}"
        if [[ -z "$target" ]]; then
          print -u2 -r -- "[tm] usage: tm new <name>"
          return 1
        fi
        if ! _tm_valid_name "$target"; then
          print -u2 -r -- "[tm] error: session name must be lowercase letters/digits/hyphens/underscores."
          return 1
        fi
        if ! tmux has-session -t "=$target" 2>/dev/null; then
          tmux new-session -d -s "$target" || return 1
          local kind="persisted"
          [[ "$target" == "$primary" ]] && kind="primary"
          tmux set-option -t "=$target:" @session_kind "$kind" 2>/dev/null
        fi
        _tm_attach_or_switch "$target"
        ;;

      attach|a|open|switch)
        local raw="${1-}"
        local target="${raw:l}"
        if [[ -z "$target" ]]; then
          print -u2 -r -- "[tm] usage: tm attach <session-name>"
          return 1
        fi
        if ! tmux has-session -t "=$target" 2>/dev/null; then
          print -u2 -r -- "[tm] error: session '$target' not found (use 'tm new $target' to create a persisted session)."
          return 1
        fi
        tmux set-option -t "=$target:" -u @session_detached_at 2>/dev/null
        tmux set-option -t "=$target:" -u @purgatory_expires_at 2>/dev/null
        _tm_attach_or_switch "$target"
        ;;

      persist|pin)
        local cur=""
        cur="$(_tm_current_session 2>/dev/null)" || {
          print -u2 -r -- "[tm] error: must be inside a tmux session to persist."
          return 1
        }
        if (( $# == 0 )); then
          zsh -f "$ctl" persist-popup "$cur"
        else
          local target="${1:l}"
          target="${target// /-}"
          if zsh -f "$ctl" persist "$cur" "$target"; then
            print -r -- "${c_blu}󰐃${c_rst} persisted session as ${c_bld}${target}${c_rst}"
          else
            return 1
          fi
        fi
        ;;

      demote|unpin|unpersist)
        local target="${1-}"
        if [[ -z "$target" ]]; then
          target="$(_tm_current_session 2>/dev/null)" || {
            print -u2 -r -- "[tm] usage: tm demote <session-name>"
            return 1
          }
        fi
        target="${target:l}"
        if zsh -f "$ctl" demote "$target"; then
          print -r -- "${c_mut}󰊠${c_rst} demoted ${c_bld}${target}${c_rst} to ephemeral"
        else
          return 1
        fi
        ;;

      reopen)
        local cur=""
        cur="$(_tm_current_session 2>/dev/null)" || cur=""
        zsh -f "$ctl" reopen "$cur"
        ;;

      purgatory)
        zsh -f "$ctl" purgatory
        ;;

      prune)
        local killed=""
        killed="$(zsh -f "$ctl" reap --all)" || return 1
        if (( ${killed:-0} > 0 )); then
          print -r -- "${c_yel}󰃢${c_rst} cleared ${killed} item(s) from purgatory"
        else
          print -r -- "${c_mut}[tm] purgatory is already empty.${c_rst}"
        fi
        ;;

      mv|rename)
        local target="" raw_new=""
        if (( $# == 2 )); then
          target="${1:l}"
          raw_new="$2"
        elif (( $# == 1 )); then
          target="$(_tm_current_session 2>/dev/null)" || {
            print -u2 -r -- "[tm] error: must be inside tmux to rename current session."
            return 1
          }
          raw_new="$1"
        else
          print -u2 -r -- "[tm] usage: tm mv [<target>] <new-name>"
          return 1
        fi

        local new_name="${raw_new:l}"
        new_name="${new_name// /-}"

        if [[ "$target" == "$primary" ]]; then
          print -u2 -r -- "[tm] error: cannot rename primary session '$primary'."
          return 1
        fi
        if ! _tm_valid_name "$new_name"; then
          print -u2 -r -- "[tm] error: name must be lowercase letters/digits/hyphens/underscores."
          return 1
        fi
        if [[ "$new_name" == "$primary" ]]; then
          print -u2 -r -- "[tm] error: '$primary' is reserved for the primary session."
          return 1
        fi
        if ! tmux has-session -t "=$target" 2>/dev/null; then
          print -u2 -r -- "[tm] error: session '$target' not found."
          return 1
        fi
        if [[ "$new_name" != "$target" ]] && tmux has-session -t "=$new_name" 2>/dev/null; then
          print -u2 -r -- "[tm] error: session '$new_name' already exists."
          return 1
        fi

        tmux rename-session -t "=$target" "$new_name" || return 1
        tmux refresh-client -S 2>/dev/null
        print -r -- "[tm] renamed: '$target' -> '$new_name'"
        ;;

      kill|rm)
        local target="${1-}"
        if [[ "$target" == "-a" || "$target" == "--all" ]]; then
          tmux kill-server 2>/dev/null || { print -u2 -r -- "[tm] error: no active sessions."; return 1; }
          print -r -- "[tm] deleted: all sessions"
        elif [[ -n "$target" ]]; then
          target="${target:l}"
          tmux kill-session -t "=$target" 2>/dev/null || { print -u2 -r -- "[tm] error: session '$target' not found."; return 1; }
          print -r -- "[tm] deleted: session '$target'"
        else
          print -u2 -r -- "[tm] usage: tm kill <target> | -a, --all"
          return 1
        fi
        ;;

      logs)
        local follow=0 target=""
        if [[ "${1-}" == "-f" || "${1-}" == "--follow" ]]; then
          follow=1
          target="${2-}"
        else
          target="${1-}"
        fi
        target="${target:l}"
        if [[ -z "$target" ]]; then
          print -u2 -r -- "[tm] usage: tm logs [-f, --follow] <target>"
          return 1
        fi
        tmux has-session -t "=$target" 2>/dev/null || { print -u2 -r -- "[tm] error: session '$target' not found."; return 1; }

        if (( follow )); then
          local log_file=""
          log_file="$(mktemp "${TMPDIR:-/tmp}/tm-tail-XXXXXX.log")" || return 1
          {
            tmux pipe-pane -t "=${target}:" "cat >> ${(q)log_file}" || return 1
            print -r -- "[tm] tailing active pane of '$target' (ctrl+c to stop)..."
            tail -f "$log_file"
          } always {
            tmux pipe-pane -t "=${target}:" 2>/dev/null
            rm -f "$log_file"
          }
        else
          local term_width="${COLUMNS:-$(tput cols 2>/dev/null || print -r -- 80)}"
          local border="$(printf '%*s' $(( term_width > 5 ? term_width - 5 : 40 )) '' | tr ' ' '─')"
          print -r -- "[tm] $border"
          tmux capture-pane -pe -t "=${target}:" 2>/dev/null | awk '
            BEGIN { blank = "" }
            {
              sub(/\r$/, ""); clean = $0; gsub(/\x1B\[[0-9;]*[a-zA-Z]/, "", clean)
              if (clean ~ /^[ \t]*$/) { blank = blank $0 "\033[0m\n" }
              else { if (blank != "") { printf "%s", blank; blank = "" }; print $0 "\033[0m" }
            }' || { print -u2 -r -- "[tm] error: failed to capture '$target'."; return 1; }
          print -r -- "[tm] $border"
        fi
        ;;

      notify)
        zsh -f "$ctl" notify "$@"
        ;;

      reload)
        tmux source-file ~/.tmux.conf || return 1
        zsh -f "$ctl" notify --level success --title "Config reloaded" 2>/dev/null
        print -r -- "[tm] reloaded: ~/.tmux.conf"
        ;;

      *)
        print -u2 -r -- "[tm] unknown command: '$cmd'"
        print -u2 -r -- ""
        _tm_usage >&2
        return 1
        ;;
    esac
  } always {
    unfunction _tm_usage _tm_valid_name _tm_current_session _tm_attach_or_switch _tm_ls 2>/dev/null
  }
}


# ==============================================================================
# Completions
# ==============================================================================

_tm() {
  setopt local_options extended_glob
  local context state state_descr
  local -a line subcommands sessions persisted_sessions
  local -A opt_args

  local primary="${${TMUX_PRIMARY_SESSION:-home}:l}"
  local name kind
  while IFS=$'\t' read -r name kind; do
    [[ -n "$name" ]] || continue
    [[ "$kind" == "internal" || "$name" == "__purgatory" ]] && continue
    sessions+=("$name")
    if [[ "$kind" == "persisted" ]] || [[ -z "$kind" && "$name" != "$primary" ]]; then
      persisted_sessions+=("$name")
    fi
  done < <(tmux list-sessions -F $'#{session_name}\t#{@session_kind}' 2>/dev/null)

  subcommands=(
    'ls:List persisted and ephemeral sessions'
    'pick:Open the floating interactive session picker (Ctrl+S)'
    'home:Show the animated homescreen'
    'new:Create a new persisted session and attach'
    'attach:Attach or switch to an existing session'
    'persist:Promote current session to persisted (or open floating modal)'
    'demote:Demote a persisted session back to ephemeral'
    'reopen:Resurrect the most recently closed pane, tab, or session from purgatory'
    'purgatory:List closed panes, tabs, and sessions waiting in purgatory'
    'prune:Kill everything currently in purgatory now'
    'mv:Rename a session without changing persistence'
    'kill:Kill a session or all sessions'
    'logs:Snapshot or stream a session pane'
    'notify:Show a floating top-right tmux notification card'
    'reload:Reload ~/.tmux.conf'
  )

  _arguments -C \
    '1: :->cmd' \
    '*:: :->args'

  case "$state" in
    cmd)
      _describe -t commands 'tm command' subcommands
      ;;
    args)
      case "$line[1]" in
        attach|a|open|switch)
          (( CURRENT == 2 )) && _wanted sessions expl 'session' compadd -a sessions
          ;;
        demote|unpin|unpersist)
          (( CURRENT == 2 )) && _wanted sessions expl 'persisted session' compadd -a persisted_sessions
          ;;
        kill|rm)
          if (( CURRENT == 2 )); then
            local -a kill_opts=('-a:Kill all sessions' '--all:Kill all sessions')
            _describe -t options 'option' kill_opts
            _wanted sessions expl 'session' compadd -a sessions
          fi
          ;;
        mv|rename)
          (( CURRENT == 2 )) && _wanted sessions expl 'session' compadd -a sessions
          ;;
        logs)
          if (( CURRENT == 2 )); then
            local -a log_opts=('-f:Stream live output' '--follow:Stream live output')
            _describe -t options 'option' log_opts
            _wanted sessions expl 'session' compadd -a sessions
          elif (( CURRENT == 3 )) && [[ "${words[2]}" == (-f|--follow) ]]; then
            _wanted sessions expl 'session' compadd -a sessions
          fi
          ;;
      esac
      ;;
  esac
}

if (( $+functions[compdef] )); then
  compdef _tm tm
fi


# ==============================================================================
# Long-command toasts
# ==============================================================================
# When a command runs for at least $TMUX_CMD_NOTIFY_AFTER seconds (default 10),
# every attached tmux client gets a toast when it finishes, except the one
# already watching it. TMUX_CMD_NOTIFY=0 turns this off, and programs listed in
# TMUX_CMD_NOTIFY_IGNORE (editors, pagers, ssh, monitors) never notify.

if [[ -n ${TMUX-} && -n ${TMUX_PANE-} ]]; then
  zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null

  (( ${+TMUX_CMD_NOTIFY_IGNORE} )) || typeset -ga TMUX_CMD_NOTIFY_IGNORE=(
    vi vim nvim nano emacs hx less more man bat ssh mosh tmux tm
    top htop btop watch hwatch fzf lazygit tig yazi ranger
  )

  _tm_cmd_preexec() {
    typeset -g _tm_cmd_line="$1" _tm_cmd_started="$EPOCHSECONDS"
  }

  _tm_cmd_precmd() {
    local -i exit_code=$?
    emulate -L zsh
    [[ -n ${_tm_cmd_started-} ]] || return 0
    local -i elapsed=$(( EPOCHSECONDS - _tm_cmd_started ))
    local line="$_tm_cmd_line"
    unset _tm_cmd_started _tm_cmd_line

    (( ${TMUX_CMD_NOTIFY:-1} && elapsed >= ${TMUX_CMD_NOTIFY_AFTER:-10} )) || return 0

    # Look past env assignments and prefix commands to find the program actually run.
    local -a words=(${(z)line})
    while (( $#words )) && [[ $words[1] == (*=*|sudo|time|nocorrect|noglob|command|builtin|exec|env) ]]; do
      shift words
    done
    (( $#words )) || return 0
    (( ${TMUX_CMD_NOTIFY_IGNORE[(Ie)${words[1]:t}]} )) && return 0

    local ctl="${${_DOTFILES_INIT_SCRIPT:+${_DOTFILES_INIT_SCRIPT:h}}:-$HOME/dotfiles/custom}/modules/public/tmux/scripts/session-ctl.zsh"
    zsh -f "$ctl" cmd-done "$TMUX_PANE" "$exit_code" "$elapsed" "$line" &>/dev/null &!
  }

  preexec_functions+=(_tm_cmd_preexec)
  precmd_functions=(_tm_cmd_precmd "${precmd_functions[@]}")
fi
