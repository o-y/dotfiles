# ==============================================================================
# qrepeat.zsh — Command Repeater & Watcher
# ==============================================================================

__qrepeat_usage() {
  local -i fd=${1:-1}
  _qlib_cli_help $fd "qrepeat" "Repeat a command on an interval with live controls" \
    "qrepeat [options] <interval> [--] <command...>" \
"
Interval:
  Number with optional unit: ms, s (default), m, h, d
  Examples: 500ms, 2s, 5, 1.5m, 1h, 1d

Options:
  -n, --count=<N>     Stop after N iterations
  -c, --clear         Clear screen before each run (DEC 2026 sync)
  -d, --diff          Highlight lines that changed since the previous run
  -s, --shell         Evaluate command as a shell string (for pipes/redirects)
      --until-pass    Stop as soon as command exits 0
      --until-fail    Stop as soon as command exits non-zero
      --backoff       Double wait interval on consecutive failures (cap 300s)
  -q, --quiet         Omit iteration header rule and summary
  -h, --help          Show this help message

Interactive Keys (during wait on a TTY):
  Enter / Space       Run next iteration immediately
  p                   Pause / resume timer
  q / Ctrl+C          Quit cleanly with summary

Examples:
  qrepeat 2s curl -sf http://localhost:8080/health
  qrepeat --until-pass 1s nc -z localhost 5432
  qrepeat -c -d 5s -- git status -s"
}

# Parses an interval string into float seconds in REPLY. Returns 1 if invalid.
__qrepeat_parse_interval() {
  emulate -L zsh
  setopt extended_glob

  local raw="${1:l}"
  local num="" unit=""
  local -a match mbegin mend

  if [[ "$raw" == (#b)([0-9]##(.[0-9]##)#)(ms|s|m|h|d|) ]]; then
    num="${match[1]}"
    unit="${match[3]:-s}"
  else
    return 1
  fi

  local -F secs=$num
  case "$unit" in
    ms) (( secs = secs / 1000.0 )) ;;
    s)  ;;
    m)  (( secs = secs * 60.0 )) ;;
    h)  (( secs = secs * 3600.0 )) ;;
    d)  (( secs = secs * 86400.0 )) ;;
    *)  return 1 ;;
  esac

  (( secs > 0.0 )) || return 1
  REPLY="$secs"
  return 0
}

# Zero-fork wait helper. Returns:
#   0 -> timer elapsed or user triggered immediate run
#   1 -> user pressed 'q' / Esc to quit
#   2 -> user pressed Ctrl+C (0x03)
__qrepeat_wait() {
  emulate -L zsh
  setopt local_traps
  zmodload -F zsh/datetime p:EPOCHREALTIME 2>/dev/null
  zmodload -F zsh/system b:sysread 2>/dev/null
  zmodload -i zsh/zselect 2>/dev/null

  local -F wait_secs=$1
  local -i quiet=$2

  # Non-TTY: simple zero-fork zselect wait
  if [[ ! -t 0 || ! -t 1 || ! -r /dev/tty ]]; then
    if (( $+builtins[zselect] )); then
      local cs_str
      printf -v cs_str '%.0f' $(( wait_secs * 100.0 ))
      local -i cs=$(( cs_str > 0 ? cs_str : 1 ))
      zselect -t $cs
    else
      sleep "$wait_secs"
    fi
    return 0
  fi

  local tty_fd
  exec {tty_fd}<>/dev/tty 2>/dev/null || { sleep "$wait_secs"; return 0 }

  local -A c
  _qlib_ansi_palette c $tty_fd

  # Use raw non-canonical mode (-icanon -echo -isig) so Ghostty does NOT detect
  # this as a password prompt (which triggers on icanon + -echo) and Ctrl+C
  # arrives synchronously as 0x03 via sysread.
  local old_stty=""
  old_stty="$(stty -g <&$tty_fd 2>/dev/null)" || { exec {tty_fd}<&-; sleep "$wait_secs"; return 0; }
  stty -echo -icanon -isig min 1 time 0 <&$tty_fd 2>/dev/null

  local LC_NUMERIC=C
  local -F deadline=$(( EPOCHREALTIME + wait_secs ))
  local -F remaining=$wait_secs slice=0.1
  local -i paused=0 ret=0
  local key="" drain="" seq="" rem_str="" frame=""

  trap 'ret=2; return 2' INT TERM HUP

  {
    (( ! quiet )) && builtin print -rn -u $tty_fd -- "${_QLIB_ANSI_HIDE_CURSOR}"

    while true; do
      if (( ! paused )); then
        (( remaining = deadline - EPOCHREALTIME ))
        (( remaining <= 0.0 )) && break
      fi

      if (( ! quiet )); then
        if (( paused )); then
          frame="${_QLIB_ANSI_BSU}"$'\r'"${c[yellow]}paused${c[reset]} ${c[dim]}${c[sep]} p resume ${c[sep]} Enter now ${c[sep]} q quit${c[reset]}${_QLIB_ANSI_CLEAR_EOL}${_QLIB_ANSI_ESU}"
        else
          printf -v rem_str '%.1f' "$remaining"
          frame="${_QLIB_ANSI_BSU}"$'\r'"${c[dim]}next in ${rem_str}s ${c[sep]} Enter now ${c[sep]} p pause ${c[sep]} q quit${c[reset]}${_QLIB_ANSI_CLEAR_EOL}${_QLIB_ANSI_ESU}"
        fi
        builtin print -rn -u $tty_fd -- "$frame"
      fi

      slice=0.1
      (( ! paused && remaining < slice )) && slice=$remaining

      key=""
      if (( paused )); then
        if (( $+builtins[sysread] )); then
          sysread -i $tty_fd -s 1 key 2>/dev/null || { ret=1; break }
        else
          read -r -u $tty_fd -k 1 key || { ret=1; break }
        fi
      else
        if (( $+builtins[sysread] )); then
          sysread -i $tty_fd -s 1 -t $slice key 2>/dev/null || continue
        else
          read -r -u $tty_fd -t $slice -k 1 key || continue
        fi
      fi

      case "$key" in
        $'\n'|$'\r'|' ')
          ret=0; break
          ;;
        'p'|'P')
          if (( paused )); then
            paused=0
            (( deadline = EPOCHREALTIME + remaining ))
          else
            paused=1
          fi
          ;;
        $'\x03')
          ret=2; break
          ;;
        $'\e')
          # Drain CSI/focus/mouse/arrow sequences so window focus changes never kill qrepeat!
          seq=""
          while (( $+builtins[sysread] )) && sysread -i $tty_fd -t 0.02 -s 1 drain 2>/dev/null; do
            seq+="$drain"
            [[ "$drain" == [A-Za-z~] ]] && break
          done
          if [[ "$seq" == "[M" ]]; then
            sysread -i $tty_fd -t 0.02 -s 3 drain 2>/dev/null || true
            continue
          fi
          [[ -z "$seq" ]] && { ret=1; break; }
          ;;
        'q'|'Q'|$'\x04')
          ret=1; break
          ;;
      esac
    done
  } always {
    local cleanup="${_QLIB_ANSI_BSU}"$'\r'"${_QLIB_ANSI_CLEAR_EOL}${_QLIB_ANSI_SHOW_CURSOR}${_QLIB_ANSI_ESU}"
    (( ! quiet )) && builtin print -rn -u $tty_fd -- "$cleanup"
    [[ -n "$old_stty" ]] && stty "$old_stty" <&$tty_fd 2>/dev/null
    exec {tty_fd}<&-
  }

  return $ret
}

qrepeat() {
  emulate -L zsh
  setopt local_traps
  zmodload -F zsh/datetime b:strftime p:EPOCHSECONDS p:EPOCHREALTIME 2>/dev/null

  local -a opt_help opt_count opt_clear opt_diff opt_shell opt_upass opt_ufail opt_backoff opt_quiet
  if ! zparseopts -D -F -- \
    h=opt_help      -help=opt_help \
    n:=opt_count    -count:=opt_count \
    c=opt_clear     -clear=opt_clear \
    d=opt_diff      -diff=opt_diff \
    s=opt_shell     -shell=opt_shell \
    -until-pass=opt_upass \
    -until-fail=opt_ufail \
    -backoff=opt_backoff \
    q=opt_quiet     -quiet=opt_quiet; then
    __qrepeat_usage 2
    return 1
  fi

  if (( $#opt_help )); then
    __qrepeat_usage 1
    return 0
  fi

  [[ "${1:-}" == "--" ]] && shift

  if (( $# < 2 )); then
    __qrepeat_usage 2
    return 1
  fi

  local raw_interval="$1"
  shift
  [[ "${1:-}" == "--" ]] && shift

  if (( $# == 0 )); then
    _qlib_cli_err qrepeat "missing command to execute"
    __qrepeat_usage 2
    return 1
  fi

  local REPLY
  if ! __qrepeat_parse_interval "$raw_interval"; then
    _qlib_cli_err qrepeat "invalid interval '$raw_interval'"
    _qlib_cli_hint "use a positive duration like 500ms, 5s, 2m, 1h, or 1d"
    return 1
  fi
  local -F base_interval=$REPLY

  local -i max_runs=0
  if (( $#opt_count )); then
    local cval="${opt_count[-1]#=}"
    if [[ "$cval" != <1-> ]]; then
      _qlib_cli_err qrepeat "-n/--count requires a positive integer (got '$cval')"
      return 1
    fi
    max_runs=$cval
  fi

  local -a cmd=("$@")
  local -i do_clear=$#opt_clear do_diff=$#opt_diff use_shell=$#opt_shell
  local -i until_pass=$#opt_upass until_fail=$#opt_ufail use_backoff=$#opt_backoff
  local -i quiet=$#opt_quiet

  local -A c
  _qlib_ansi_palette c 1

  local -i iter=0 passes=0 fails=0 last_rc=0 interrupted=0 i=0 wait_rc=0
  local -F cur_interval=$base_interval t0=0.0 elapsed=0.0
  local -a prev_lines=() cur_lines=()
  local cmd_display="${(j: :)cmd}" now_str="" out="" hdr_prefix="" dur_str="" badge=""

  trap 'interrupted=1' INT TERM

  while (( ! interrupted )); do
    (( iter++ ))
    t0=$EPOCHREALTIME

    if (( do_clear && ! do_diff )) && [[ -t 1 ]]; then
      builtin print -rn -- "${_QLIB_ANSI_BSU}${_QLIB_ANSI_CLEAR_SCREEN}${_QLIB_ANSI_ESU}"
    fi

    now_str=""
    if (( $+builtins[strftime] )); then
      strftime -s now_str '%H:%M:%S' "$EPOCHSECONDS"
    fi

    out=""
    if (( do_diff )); then
      if (( use_shell )); then
        out="$(eval "${(j: :)cmd}" 2>&1)"
        last_rc=$?
      else
        out="$("${cmd[@]}" 2>&1)"
        last_rc=$?
      fi
    else
      if (( ! quiet )); then
        hdr_prefix="${c[dim]}${c[rule]}${c[rule]} #${iter} ${c[sep]} ${now_str} ${c[sep]} every ${raw_interval} ${c[sep]} ${cmd_display}${c[reset]}"
        print -r -- "$hdr_prefix"
      fi
      if (( use_shell )); then
        eval "${(j: :)cmd}"
        last_rc=$?
      else
        "${cmd[@]}"
        last_rc=$?
      fi
    fi

    (( interrupted )) && { (( iter-- )); break; }

    elapsed=$(( EPOCHREALTIME - t0 ))
    _qlib_cli_fmt_duration "$elapsed"
    dur_str="$REPLY"

    if (( last_rc == 0 )); then
      (( passes++ ))
      cur_interval=$base_interval
    else
      (( fails++ ))
      if (( use_backoff )); then
        (( cur_interval = cur_interval * 2.0 ))
        (( cur_interval > 300.0 )) && cur_interval=300.0
      fi
    fi

    if (( do_diff )); then
      if (( do_clear )) && [[ -t 1 ]]; then
        builtin print -rn -- "${_QLIB_ANSI_BSU}${_QLIB_ANSI_CLEAR_SCREEN}${_QLIB_ANSI_ESU}"
      fi
      if (( ! quiet )); then
        badge="${c[green]}exit 0${c[reset]}"
        (( last_rc != 0 )) && badge="${c[red]}exit ${last_rc}${c[reset]}"
        print -r -- "${c[dim]}${c[rule]}${c[rule]} #${iter} ${c[sep]} ${now_str} ${c[sep]} ${dur_str} ${c[sep]}${c[reset]} ${badge}"
      fi
      if [[ -n "$out" ]]; then
        cur_lines=("${(@f)out}")
      else
        cur_lines=()
      fi
      for (( i = 1; i <= $#cur_lines; i++ )); do
        if (( iter > 1 )) && [[ "${cur_lines[i]}" != "${prev_lines[i]:-}" ]]; then
          print -r -- "${c[yellow]}${cur_lines[i]}${c[reset]}"
        else
          print -r -- "${cur_lines[i]}"
        fi
      done
      prev_lines=("${cur_lines[@]}")
    elif (( ! quiet && last_rc != 0 )); then
      print -u2 -r -- "${c[red]}${c[err]} exit ${last_rc}${c[reset]} ${c[dim]}(${dur_str})${c[reset]}"
    fi

    (( interrupted )) && break
    (( until_pass && last_rc == 0 )) && break
    (( until_fail && last_rc != 0 )) && break
    (( max_runs > 0 && iter >= max_runs )) && break

    __qrepeat_wait "$cur_interval" "$quiet"
    wait_rc=$?
    if (( wait_rc == 2 )); then
      interrupted=1
      break
    elif (( wait_rc != 0 )); then
      break
    fi
  done

  if (( ! quiet )) && [[ -t 2 ]]; then
    local -A c2
    _qlib_ansi_palette c2 2
    print -u2 -r -- "${c2[dim]}[qrepeat] ${iter} run(s): ${c2[green]}${passes} ok${c2[reset]}${c2[dim]}, ${c2[red]}${fails} failed${c2[reset]}"
  fi

  (( interrupted )) && return 130
  return $last_rc
}

##
## qrepeat — Zsh Completions
##
_qrepeat_intervals() {
  if [[ "$PREFIX" == <1-> ]]; then
    local n="$PREFIX"
    _qlib_comp_values intervals 'interval' \
      "${n}ms:${n} milliseconds" \
      "${n}s:${n} seconds" \
      "${n}m:${n} minutes" \
      "${n}h:${n} hours" \
      "${n}d:${n} days"
    return
  fi

  _qlib_comp_values intervals 'interval' \
    '500ms:half a second' \
    '1s:every second' \
    '2s:every 2 seconds' \
    '5s:every 5 seconds' \
    '10s:every 10 seconds' \
    '30s:every 30 seconds' \
    '1m:every minute' \
    '5m:every 5 minutes' \
    '15m:every 15 minutes' \
    '1h:every hour'
}

_qrepeat() {
  local context state state_descr line
  typeset -A opt_args

  _arguments -S -C \
    '(- *)'{-h,--help}'[Show usage]' \
    '(-n --count)'{-n+,--count=}'[Stop after N iterations]:count:(1 3 5 10 20 50)' \
    '(-c --clear)'{-c,--clear}'[Clear screen before each run]' \
    '(-d --diff)'{-d,--diff}'[Highlight lines changed from previous run]' \
    '(-s --shell)'{-s,--shell}'[Evaluate command as a shell string]' \
    '--until-pass[Stop when command exits 0]' \
    '--until-fail[Stop when command exits non-zero]' \
    '--backoff[Exponential backoff on failures]' \
    '(-q --quiet)'{-q,--quiet}'[Suppress headers and summary]' \
    '1:interval:_qrepeat_intervals' \
    '*:::command:_normal -p qrepeat'
}
if (( $+functions[compdef] )); then compdef _qrepeat qrepeat; fi
