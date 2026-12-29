# ==============================================================================
# qlibraries/ansi.zsh — Terminal Capabilities, SGR Palette & Sync Primitives
# ==============================================================================
# Single responsibility: ANSI/DEC escape constants, runtime TTY/NO_COLOR/UTF-8
# capability detection, palette population, and ANSI-aware visible width helpers.
# Zero top-level forks or I/O; safe to compile into _zsh_deferred_load.
# ==============================================================================

typeset -g  _QLIB_ANSI_BSU=$'\e[?2026h'
typeset -g  _QLIB_ANSI_ESU=$'\e[?2026l'
typeset -g  _QLIB_ANSI_HIDE_CURSOR=$'\e[?25l'
typeset -g  _QLIB_ANSI_SHOW_CURSOR=$'\e[?25h'
typeset -g  _QLIB_ANSI_NO_WRAP=$'\e[?7l'
typeset -g  _QLIB_ANSI_WRAP=$'\e[?7h'
typeset -g  _QLIB_ANSI_CLEAR_EOL=$'\e[K'
typeset -g  _QLIB_ANSI_CLEAR_SCREEN=$'\e[H\e[2J'

typeset -gA _QLIB_ANSI_SGR=(
  reset    $'\e[0m'
  bold     $'\e[1m'
  dim      $'\e[2m'
  italic   $'\e[3m'
  strike   $'\e[9m'
  black    $'\e[30m'
  red      $'\e[31m'
  green    $'\e[32m'
  yellow   $'\e[33m'
  blue     $'\e[34m'
  magenta  $'\e[35m'
  cyan     $'\e[36m'
  white    $'\e[37m'
  gray     $'\e[38;5;244m'
  muted    $'\e[38;5;240m'
  bg_dim   $'\e[48;5;236m'
)

# Returns 0 if ANSI color output should be emitted to fd ($1, default 1).
_qlib_ansi_enabled() {
  emulate -L zsh
  local -i fd=${1:-1}
  [[ -n "${QUTIL_FORCE_COLOR:-}" && "${QUTIL_FORCE_COLOR}" != "0" ]] && return 0
  [[ -n "${CLICOLOR_FORCE:-}" && "${CLICOLOR_FORCE}" != "0" ]] && return 0
  [[ -n "${NO_COLOR:-}" || "${TERM:-}" == "dumb" ]] && return 1
  [[ -t $fd ]]
}

# Returns 0 if UTF-8 symbols should be used (vs ASCII fallback).
_qlib_ansi_utf8() {
  emulate -L zsh
  [[ "${QUTIL_ASCII:-0}" == "1" ]] && return 1
  local locale="${${LC_ALL:-${LC_CTYPE:-${LANG:-}}}:l}"
  [[ "$locale" == *(utf-8|utf8)* ]]
}

# Populates a caller-owned associative array with SGR codes and status glyphs.
# Usage: local -A c; _qlib_ansi_palette c [fd=1]
_qlib_ansi_palette() {
  emulate -L zsh
  local target="$1"
  local -i fd=${2:-1}
  local -a pairs=()

  if _qlib_ansi_enabled $fd; then
    pairs=("${(@kv)_QLIB_ANSI_SGR}")
  else
    local k
    for k in "${(@k)_QLIB_ANSI_SGR}"; do
      pairs+=("$k" "")
    done
  fi

  if _qlib_ansi_utf8; then
    pairs+=(
      bullet '▸'
      ok     '✓'
      err    '✗'
      warn   '▲'
      arrow  '→'
      sep    '·'
      star   '★'
      hint   '↳'
      left   '‹'
      right  '›'
      pipe   '│'
      rule   '─'
      ellip  '…'
    )
  else
    pairs+=(
      bullet '>'
      ok     '+'
      err    'x'
      warn   '!'
      arrow  '->'
      sep    '|'
      star   '*'
      hint   '->'
      left   '<'
      right  '>'
      pipe   '|'
      rule   '-'
      ellip  '...'
    )
  fi

  set -A "$target" "${pairs[@]}"
}

# Sets REPLY to the printable character count of $1 (stripping ANSI CSI codes).
_qlib_ansi_visible_len() {
  emulate -L zsh
  setopt extended_glob
  local stripped="${1//$'\e'\[[0-9;?]#[@-~]/}"
  REPLY=${#stripped}
}

# Sets REPLY to a plain string truncated on the right to at most $2 chars.
_qlib_ansi_truncate() {
  emulate -L zsh
  local text="$1"
  local -i max_len=$2
  if (( max_len <= 0 )); then
    REPLY=""
    return 0
  fi
  if (( ${#text} <= max_len )); then
    REPLY="$text"
    return 0
  fi

  local ellip='…'
  _qlib_ansi_utf8 || ellip='...'
  local -i elen=${#ellip}
  if (( max_len <= elen )); then
    REPLY="${text[1,max_len]}"
  else
    REPLY="${text[1,max_len - elen]}${ellip}"
  fi
}

# Sets REPLY to a plain path truncated from the left (keeping filename visible).
_qlib_ansi_truncate_left() {
  emulate -L zsh
  local text="$1"
  local -i max_len=$2
  if (( max_len <= 0 )); then
    REPLY=""
    return 0
  fi
  if (( ${#text} <= max_len )); then
    REPLY="$text"
    return 0
  fi

  local ellip='…'
  _qlib_ansi_utf8 || ellip='...'
  local -i elen=${#ellip}
  if (( max_len <= elen )); then
    REPLY="${text[-max_len,-1]}"
  else
    REPLY="${ellip}${text[-(max_len - elen),-1]}"
  fi
}

