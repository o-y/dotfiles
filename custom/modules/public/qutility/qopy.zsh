# ==============================================================================
# qopy.zsh — Universal Platform/SSH/Tmux-Aware Clipboard Utility
# ==============================================================================

# Optional env config:
#   QOPY_OSC52_TMUX=auto|always|never  (default: auto)
#   QOPY_OSC52_LIMIT=74994             (max base64 bytes before warning)

__qopy_usage() {
  local -i fd=${1:-1}
  _qlib_cli_help $fd "qopy" "Universal clipboard utility (local, SSH/OSC 52, tmux)" \
    "qopy [options] [file...]
<command> | qopy [options]" \
"
Options:
  -n, --trim       Strip trailing newline(s) before copying
  -t, --tee        Also write the copied content to stdout (for pipelines)
  -p, --paste      Print current clipboard contents to stdout
  -q, --quiet      Suppress status confirmation on stderr
      --osc52      Force OSC 52 terminal escape sequence
      --tmux       Wrap OSC 52 in tmux DCS passthrough
  -h, --help       Show this help message

Examples:
  pwd | qopy -n
  qopy README.md
  git diff | qopy -t | less"
}

__qopy_paste() {
  emulate -L zsh
  case "$OSTYPE" in
    darwin*)
      if (( $+commands[pbpaste] )); then
        pbpaste
        return $?
      fi
      ;;
    linux*)
      if [[ -n "${WAYLAND_DISPLAY:-}" ]] && (( $+commands[wl-paste] )); then
        wl-paste --no-newline 2>/dev/null || wl-paste
        return $?
      elif [[ -n "${DISPLAY:-}" ]] && (( $+commands[xclip] )); then
        xclip -o -selection clipboard
        return $?
      elif [[ -n "${DISPLAY:-}" ]] && (( $+commands[xsel] )); then
        xsel --clipboard --output
        return $?
      elif (( $+commands[powershell.exe] )); then
        powershell.exe -NoProfile -Command Get-Clipboard
        return $?
      fi
      ;;
  esac
  _qlib_cli_err qopy "no supported local clipboard paste tool found for '$OSTYPE'"
  return 1
}

__qopy_send_osc52() {
  emulate -L zsh
  local src="$1"
  local -i force_tmux=$2

  if (( ! $+commands[base64] )); then
    _qlib_cli_err qopy "'base64' is required for OSC 52 clipboard transfer"
    return 1
  fi

  local b64
  b64="$(base64 < "$src")" || return 1
  b64="${b64//$'\n'/}"
  b64="${b64//$'\r'/}"

  local -i limit=${QOPY_OSC52_LIMIT:-74994}
  if (( ${#b64} > limit )); then
    _qlib_cli_warn qopy "payload (${#b64} B base64) exceeds typical OSC 52 limit (${limit} B); terminal may truncate"
  fi

  local tmux_mode="${QOPY_OSC52_TMUX:-auto}"
  local -i wrap_tmux=0
  if (( force_tmux )) || [[ "$tmux_mode" == "always" ]]; then
    wrap_tmux=1
  elif [[ "$tmux_mode" == "auto" && -n "${TMUX:-}" ]]; then
    wrap_tmux=1
  fi

  local seq
  if (( wrap_tmux )); then
    seq=$'\ePtmux;\e\e]52;c;'"${b64}"$'\a\e\\'
  else
    seq=$'\e]52;c;'"${b64}"$'\a'
  fi

  if ! ( print -rn -- "$seq" > /dev/tty ) 2>/dev/null; then
    print -rn -- "$seq"
  fi
}

qopy() {
  emulate -L zsh
  setopt local_traps
  zmodload -F zsh/stat b:zstat 2>/dev/null

  local -a opt_help opt_trim opt_tee opt_paste opt_quiet opt_osc52 opt_tmux
  if ! zparseopts -D -E -F -- \
    h=opt_help   -help=opt_help \
    n=opt_trim   -trim=opt_trim \
    t=opt_tee    -tee=opt_tee \
    p=opt_paste  -paste=opt_paste \
    q=opt_quiet  -quiet=opt_quiet \
    -osc52=opt_osc52 \
    -tmux=opt_tmux; then
    __qopy_usage 2
    return 1
  fi

  [[ "${1:-}" == "--" ]] && shift

  if (( $#opt_help )); then
    __qopy_usage 1
    return 0
  fi

  if (( $#opt_paste )); then
    if (( $# )); then
      _qlib_cli_err qopy "--paste does not accept file arguments"
      return 1
    fi
    __qopy_paste
    return $?
  fi

  if [[ -t 0 ]] && (( $# == 0 )); then
    __qopy_usage 2
    return 1
  fi

  # Validate all file arguments up front (never fall back to blocking stdin)
  local arg
  if (( $# > 0 )); then
    for arg in "$@"; do
      if [[ ! -e "$arg" ]]; then
        _qlib_cli_err qopy "file not found: '$arg'"
        return 1
      elif [[ -d "$arg" ]]; then
        _qlib_cli_err qopy "'$arg' is a directory"
        return 1
      elif [[ ! -r "$arg" ]]; then
        _qlib_cli_err qopy "permission denied: '$arg'"
        return 1
      fi
    done
  fi

  local tmp="" trim_tmp=""
  tmp="$(umask 077 && mktemp "${TMPDIR:-/tmp}/.qopy.XXXXXX")" || {
    _qlib_cli_err qopy "failed to create temp file"
    return 1
  }
  local -i rc=0

  trap 'rm -f -- "$tmp" "$trim_tmp" 2>/dev/null; return 130' INT TERM HUP
  {
    if (( $# > 0 )); then
      cat -- "$@" >| "$tmp" || {
        _qlib_cli_err qopy "failed to read input file(s)"
        rc=1
        return 1
      }
    else
      cat >| "$tmp" || {
        _qlib_cli_err qopy "failed to read stdin"
        rc=1
        return 1
      }
    fi

    # Optional trailing-newline trim (binary/backslash-safe via perl or pure zsh)
    if (( $#opt_trim )); then
      trim_tmp="$(umask 077 && mktemp "${TMPDIR:-/tmp}/.qopy.trim.XXXXXX")" || { rc=1; return 1; }
      if (( $+commands[perl] )); then
        perl -0777 -pe 's/[\r\n]+\z//' "$tmp" >| "$trim_tmp" && mv -f -- "$trim_tmp" "$tmp"
      else
        local content=""
        IFS= read -r -d '' content < "$tmp" || true
        while [[ "$content" == *$'\n' || "$content" == *$'\r' ]]; do
          content="${content%?}"
        done
        print -rn -- "$content" >| "$tmp"
      fi
    fi

    # Check exact byte size without subshell forks (local array so global `reply` isn't clobbered)
    local -i size=0
    local -a st=()
    if (( $+builtins[zstat] )); then
      zstat -A st +size -- "$tmp" 2>/dev/null && size=${st[1]:-0}
    else
      size=$(wc -c < "$tmp" 2>/dev/null)
    fi

    if (( size == 0 )); then
      _qlib_cli_err qopy "empty input; nothing copied"
      rc=1
      return 1
    fi

    local backend=""
    if (( $#opt_osc52 || $#opt_tmux )) || [[ -n "${SSH_CLIENT:-}" || -n "${SSH_TTY:-}" || -n "${SSH_CONNECTION:-}" ]]; then
      __qopy_send_osc52 "$tmp" $#opt_tmux || { rc=1; return 1 }
      backend="OSC 52"
      (( $#opt_tmux )) || [[ "${QOPY_OSC52_TMUX:-auto}" == "always" ]] || [[ "${QOPY_OSC52_TMUX:-auto}" == "auto" && -n "${TMUX:-}" ]] && backend="OSC 52 (tmux)"
    else
      case "$OSTYPE" in
        darwin*)
          if (( $+commands[pbcopy] )); then
            pbcopy < "$tmp" || { rc=1; return 1 }
            backend="pbcopy"
          else
            _qlib_cli_err qopy "'pbcopy' not found"
            rc=1; return 1
          fi
          ;;
        linux*)
          # Redirect stdout/stderr to /dev/null so background X11/Wayland clipboard
          # daemons (especially xclip) never hold pipeline FDs open and hang!
          if [[ -n "${WAYLAND_DISPLAY:-}" ]] && (( $+commands[wl-copy] )); then
            wl-copy < "$tmp" >/dev/null 2>&1 || { rc=1; return 1 }
            backend="wl-copy"
          elif [[ -n "${DISPLAY:-}" ]] && (( $+commands[xclip] )); then
            xclip -selection clipboard < "$tmp" >/dev/null 2>&1 || { rc=1; return 1 }
            backend="xclip"
          elif [[ -n "${DISPLAY:-}" ]] && (( $+commands[xsel] )); then
            xsel --clipboard --input < "$tmp" >/dev/null 2>&1 || { rc=1; return 1 }
            backend="xsel"
          elif (( $+commands[clip.exe] )); then
            clip.exe < "$tmp" >/dev/null 2>&1 || { rc=1; return 1 }
            backend="clip.exe"
          elif (( $+commands[wl-copy] )); then
            wl-copy < "$tmp" >/dev/null 2>&1 || { rc=1; return 1 }
            backend="wl-copy"
          elif (( $+commands[xclip] )); then
            xclip -selection clipboard < "$tmp" >/dev/null 2>&1 || { rc=1; return 1 }
            backend="xclip"
          else
            _qlib_cli_err qopy "no clipboard tool found (install wl-copy, xclip, or xsel, or pass --osc52)"
            rc=1; return 1
          fi
          ;;
        *)
          _qlib_cli_err qopy "unsupported OS '$OSTYPE' (pass --osc52 to use terminal clipboard)"
          rc=1; return 1
          ;;
      esac
    fi

    if (( $#opt_tee )); then
      cat -- "$tmp"
    fi

    if (( ! $#opt_quiet )) && [[ -t 2 ]]; then
      local REPLY
      _qlib_cli_fmt_bytes $size
      local -A c
      _qlib_ansi_palette c 2
      _qlib_cli_ok "copied ${c[bold]}${REPLY}${c[reset]} ${c[dim]}${c[sep]} ${backend}${c[reset]}" 2
    fi
  } always {
    rm -f -- "$tmp" "$trim_tmp" 2>/dev/null
  }

  return $rc
}

alias copy=qopy

##
## qopy — Zsh Completions
##
_qopy() {
  local context state state_descr line
  typeset -A opt_args

  _arguments -S \
    '(- *)'{-h,--help}'[Show usage]' \
    '(-p --paste)'{-n,--trim}'[Strip trailing newline(s) before copying]' \
    '(-p --paste)'{-t,--tee}'[Also write copied data to stdout]' \
    '(-n --trim -t --tee --osc52 --tmux *)'{-p,--paste}'[Print current clipboard contents]' \
    '(-q --quiet)'{-q,--quiet}'[Suppress status confirmation]' \
    '--osc52[Force OSC 52 escape sequence]' \
    '--tmux[Wrap OSC 52 in tmux passthrough]' \
    '*:file:_files'
}
if (( $+functions[compdef] )); then compdef _qopy qopy copy; fi
