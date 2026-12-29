# ==============================================================================
# qlibraries/cli.zsh — Structured CLI Diagnostics, Help & Human Formatters
# ==============================================================================
# Single responsibility: uniform stderr/stdout diagnostics, styled help blocks,
# and zero-fork human formatting for byte counts and durations.
# ==============================================================================

# Error diagnostic -> stderr
# Usage: _qlib_cli_err <tool> <message>
_qlib_cli_err() {
  emulate -L zsh
  local tool="$1" msg="$2"
  local -A c
  _qlib_ansi_palette c 2
  print -u2 -r -- "${c[red]}${c[bold]}${c[err]}${c[reset]} ${c[bold]}[${tool}]${c[reset]} ${msg}"
}

# Warning diagnostic -> stderr
# Usage: _qlib_cli_warn <tool> <message>
_qlib_cli_warn() {
  emulate -L zsh
  local tool="$1" msg="$2"
  local -A c
  _qlib_ansi_palette c 2
  print -u2 -r -- "${c[yellow]}${c[warn]}${c[reset]} ${c[bold]}[${tool}]${c[reset]} ${msg}"
}

# Actionable hint -> stderr
# Usage: _qlib_cli_hint <message>
_qlib_cli_hint() {
  emulate -L zsh
  local msg="$1"
  local -A c
  _qlib_ansi_palette c 2
  print -u2 -r -- "  ${c[dim]}${c[hint]} ${msg}${c[reset]}"
}

# Informational message -> stdout (or fd $3)
# Usage: _qlib_cli_info <tool> <message> [fd=1]
_qlib_cli_info() {
  emulate -L zsh
  local tool="$1" msg="$2"
  local -i fd=${3:-1}
  local -A c
  _qlib_ansi_palette c $fd
  print -u $fd -r -- "${c[cyan]}${c[bullet]}${c[reset]} ${c[dim]}[${tool}]${c[reset]} ${msg}"
}

# Success line -> stdout (or fd $2)
# Usage: _qlib_cli_ok <message> [fd=1]
_qlib_cli_ok() {
  emulate -L zsh
  local msg="$1"
  local -i fd=${2:-1}
  local -A c
  _qlib_ansi_palette c $fd
  print -u $fd -r -- "  ${c[green]}${c[ok]}${c[reset]} ${msg}"
}

# Action step header -> stdout
# Usage: _qlib_cli_step <label> <detail>
_qlib_cli_step() {
  emulate -L zsh
  local label="$1" detail="$2"
  local -A c
  _qlib_ansi_palette c 1
  print -r -- "${c[cyan]}${c[bullet]} ${label}${c[reset]} ${detail}"
}

# Section banner (e.g. Dry Run) -> stdout
# Usage: _qlib_cli_banner <title>
_qlib_cli_banner() {
  emulate -L zsh
  local title="$1"
  local -A c
  _qlib_ansi_palette c 1
  print -r -- "${c[magenta]}${c[bold]}${c[bullet]} ${title}${c[reset]}"
}

# Renders a styled help block to fd $1 (1 for --help, 2 for usage errors).
# Body lines starting with a section heading (ending in ':') are bolded,
# and leading option/command columns are subtly highlighted when TTY-colored.
# Usage: _qlib_cli_help <fd> <name> <tagline> <usage_line> [body_text]
_qlib_cli_help() {
  emulate -L zsh
  local -i fd=$1
  local name="$2" tagline="$3" usage_line="$4" body="${5:-}"
  local -A c
  _qlib_ansi_palette c $fd

  print -u $fd -r -- "${c[cyan]}${c[bold]}${name}${c[reset]} ${c[dim]}— ${tagline}${c[reset]}"
  print -u $fd -r -- ""
  print -u $fd -r -- "${c[bold]}Usage:${c[reset]}"
  local uline
  for uline in "${(@f)usage_line}"; do
    print -u $fd -r -- "  ${uline}"
  done

  if [[ -n "$body" ]]; then
    local line
    for line in "${(@f)body}"; do
      if [[ "$line" == [A-Z]*: ]]; then
        print -u $fd -r -- "${c[bold]}${line}${c[reset]}"
      else
        print -u $fd -r -- "$line"
      fi
    done
  fi
}

# Formats a byte count into a human-readable string (pure Zsh, zero forks).
# Sets REPLY (e.g. "512 B", "1.4 KB", "12.8 MB", "2.1 GB").
_qlib_cli_fmt_bytes() {
  emulate -L zsh
  local -i bytes=${1:-0}
  if (( bytes < 1024 )); then
    REPLY="${bytes} B"
    return 0
  fi

  local -F val=$bytes
  local unit
  for unit in KB MB GB TB; do
    (( val /= 1024.0 ))
    if (( val < 1024.0 )); then
      printf -v REPLY '%.1f %s' "$val" "$unit"
      return 0
    fi
  done
  printf -v REPLY '%.1f TB' "$val"
}

# Formats a duration in seconds (float or int) into a concise string.
# Sets REPLY (e.g. "42ms", "1.4s", "2m 15s", "1h 04m").
_qlib_cli_fmt_duration() {
  emulate -L zsh
  local -F secs=${1:-0}
  (( secs < 0 )) && secs=0
  if (( secs < 1.0 )); then
    local ms_str
    printf -v ms_str '%.0f' $(( secs * 1000.0 ))
    REPLY="${ms_str}ms"
  elif (( secs < 60.0 )); then
    printf -v REPLY '%.1fs' "$secs"
  elif (( secs < 3600.0 )); then
    local total_str
    printf -v total_str '%.0f' "$secs"
    local -i total=$total_str
    local -i m=$(( total / 60 )) s=$(( total % 60 ))
    REPLY="${m}m ${s}s"
  else
    local total_str
    printf -v total_str '%.0f' "$secs"
    local -i total=$total_str
    local -i h=$(( total / 3600 )) m=$(( (total % 3600) / 60 ))
    printf -v REPLY '%dh %02dm' "$h" "$m"
  fi
}
