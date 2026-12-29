# ==============================================================================
# qfile.zsh — File Iteration, Safe Batch Rename & Media Processing
# ==============================================================================

# --- CONFIGURATION ---

typeset -ga _QFILE_VIDEO_EXTS=(mp4 mkv mov avi webm flv wmv ts m4v)
typeset -ga _QFILE_AUDIO_EXTS=(mp3 wav m4a aac flac ogg opus)
typeset -ga _QFILE_IMAGE_EXTS=(png jpg jpeg webp gif avif heic tiff bmp)

# Single source of truth for placeholder docs and completions.
# Columns: name, short, description
typeset -ga _QFILE_PLACEHOLDERS=(
  path      '{}'    'Relative path'
  noext     '{.}'   'Path w/o ext'
  name      '{/}'   'Basename'
  stem      '{/.}'  'Base w/o ext'
  dir       ''      'Directory'
  ext       ''      'Extension'
  abs       '{a}'   'Absolute path'
  absnoext  '{a.}'  'Abs w/o ext'
  lower     ''      'Lowercase basename'
  upper     ''      'Uppercase basename'
  slug      ''      'Slugified stem'
)

##
## qfile — Shared Helpers
##

__qfile_err() {
  _qlib_cli_err "qfile${1:+ $1}" "$2"
}

# Sets REPLY to 'video', 'audio', or 'image' based on lowercase extension.
__qfile_kind() {
  emulate -L zsh
  local ext="${1:e:l}"
  if (( ${_QFILE_VIDEO_EXTS[(Ie)$ext]} )); then
    REPLY="video"
  elif (( ${_QFILE_AUDIO_EXTS[(Ie)$ext]} )); then
    REPLY="audio"
  else
    REPLY="image"
  fi
}

# Populates caller's 'values' associative array with every placeholder (zero eval!).
__qfile_placeholder_values() {
  emulate -L zsh
  setopt extended_glob
  local file="$1"
  local noext="${file:r}"
  local name="${file:t}"
  local stem="${name:r}"
  local dir="${file:h}"
  local ext="${file:e}"
  local abs="${file:a}"
  local absnoext="${abs:r}"
  local lower="${name:l}"
  local upper="${name:u}"
  local slug="${stem:l}"
  slug="${slug//[^a-z0-9]##/-}"
  slug="${${slug##-##}%%-##}"

  values=(
    '{path}'     "$file"
    '{}'         "$file"
    '{noext}'    "$noext"
    '{.}'        "$noext"
    '{name}'     "$name"
    '{/}'        "$name"
    '{stem}'     "$stem"
    '{/.}'       "$stem"
    '{dir}'      "$dir"
    '{ext}'      "$ext"
    '{abs}'      "$abs"
    '{a}'        "$abs"
    '{absnoext}' "$absnoext"
    '{a.}'       "$absnoext"
    '{lower}'    "$lower"
    '{upper}'    "$upper"
    '{slug}'     "$slug"
  )
}

# Sets 'reply' to matching regular files (following symlinks to regular files).
# Excludes dotfiles by default unless include_all=1 or pattern starts with '.'.
# Usage: __qfile_match_files <recursive: 0|1> <include_all: 0|1> <patterns...>
__qfile_match_files() {
  emulate -L zsh
  setopt extended_glob

  local -i recursive=$1 include_all=$2
  shift 2

  local arg pattern
  local -aU files=()
  for arg in "$@"; do
    if [[ -e "$arg" ]]; then
      if [[ -f "$arg" ]]; then
        files+=("$arg")
      elif [[ -d "$arg" ]]; then
        # Keep literal directory path quoted so [ ] ( ) * ? inside dir names aren't globbed
        local dir_base="${arg%/}"
        if (( recursive )); then
          if (( include_all )); then
            files+=( "${dir_base}"/**/*(-DN.) )
          else
            files+=( "${dir_base}"/**/*(-N.) )
          fi
        else
          if (( include_all )); then
            files+=( "${dir_base}"/*(-DN.) )
          else
            files+=( "${dir_base}"/*(-N.) )
          fi
        fi
      fi
      continue
    fi

    for pattern in "${(@s:,:)arg}"; do
      pattern="${${pattern##[[:space:]]#}%%[[:space:]]#}"
      [[ -n "$pattern" ]] || continue

      local -i want_dots=$include_all
      [[ "$pattern" == .* || "$pattern" == */.* ]] && want_dots=1

      (( recursive )) && [[ "$pattern" != */* ]] && pattern="**/$pattern"

      if (( want_dots )); then
        files+=( ${~pattern}(-DN.) )
      else
        files+=( ${~pattern}(-N.) )
      fi
    done
  done
  reply=("${files[@]}")
}

# Splits arguments into caller's 'patterns' and 'rest' arrays.
__qfile_split_patterns() {
  [[ "${1:-}" == "--" ]] && shift
  patterns=()
  (( $# )) && patterns=("$1") && shift

  # Detect unquoted shell-expanded globs before '--' (avoid absorbing executable commands!)
  local -i separator=${argv[(i)--]} expanded=0
  local word
  if (( separator > 1 && separator <= $# )); then
    expanded=1
    for word in "${patterns[@]}" "${(@)argv[1,separator-1]}"; do
      if [[ ! -e "$word" ]]; then
        expanded=0; break
      fi
    done
    if (( expanded )); then
      for word in "${(@)argv[1,separator-1]}"; do
        if [[ ! -d "$word" && -x "$word" ]] || whence -- "$word" >/dev/null 2>&1; then
          expanded=0; break
        fi
      done
    fi
  fi
  if (( expanded )); then
    patterns+=("${(@)argv[1,separator-1]}")
    shift $(( separator - 1 ))
  fi

  [[ "${1:-}" == "--" ]] && shift
  rest=("$@")
}

# Normalizes relative paths without doubling '././'.
__qfile_norm_path() {
  if [[ "$1" == (/*|./*|../*) ]]; then
    REPLY="$1"
  else
    REPLY="./$1"
  fi
}

# Formats byte-size delta between $1 (before bytes) and $2 (after bytes). Sets REPLY.
__qfile_size_delta() {
  emulate -L zsh
  local -i before=$1 after=$2
  local -A c
  _qlib_ansi_palette c 1
  local b_str a_str
  _qlib_cli_fmt_bytes $before; b_str="$REPLY"
  _qlib_cli_fmt_bytes $after;  a_str="$REPLY"

  if (( before > 0 )); then
    local -i pct=$(( (after - before) * 100 / before ))
    if (( pct <= 0 )); then
      REPLY="${b_str} ${c[dim]}${c[arrow]}${c[reset]} ${c[green]}${a_str}${c[reset]} ${c[dim]}(${pct}%)${c[reset]}"
    else
      REPLY="${b_str} ${c[dim]}${c[arrow]}${c[reset]} ${c[yellow]}${a_str}${c[reset]} ${c[dim]}(+${pct}%)${c[reset]}"
    fi
  else
    REPLY="${a_str}"
  fi
}

# Gets file byte size via zsh/stat (zero forks). Sets REPLY.
__qfile_file_size() {
  emulate -L zsh
  zmodload -F zsh/stat b:zstat 2>/dev/null
  local -a st
  if (( $+builtins[zstat] )) && zstat -A st +size -- "$1" 2>/dev/null; then
    REPLY="${st[1]}"
  else
    REPLY=0
  fi
}

##
## qfile — Main Dispatcher
##
__qfile_usage() {
  local -i fd=${1:-1}
  _qlib_cli_help $fd "qfile" "File iteration, safe batch rename & media processing" \
    "qfile <command> [options] [...]" \
"
Commands:
  each      Batch command execution with placeholders & parallelism
  rename    Collision-safe, cycle-safe batch rename (with --undo)
  convert   Media format converter (ffmpeg / ImageMagick)
  compress  In-place or target-based image, video & audio compression
  resize    In-place or target-based aspect-preserving media resizing
  strip     Strip EXIF, GPS & container metadata from media files

Run 'qfile <command> --help' for command-specific options and examples."
}

qfile() {
  emulate -L zsh

  local cmd="${1:-}"
  (( $# )) && shift

  case "$cmd" in
    each|rename|convert|compress|resize|strip)
      __qfile_$cmd "$@"
      ;;
    -h|--help|help)
      __qfile_usage 1
      return 0
      ;;
    "")
      __qfile_usage 2
      return 1
      ;;
    *)
      __qfile_err "" "unknown command '$cmd'"
      __qfile_usage 2
      return 1
      ;;
  esac
}

##
## qfile each — Batch Command Execution
##
__qfile_usage_each() {
  local -i fd=${1:-1}
  local -A values
  __qfile_placeholder_values "./dir/My Photo.PNG"
  values+=( '{abs}' "/path/to/dir/My Photo.PNG" '{absnoext}' "/path/to/dir/My Photo" )

  local ph_lines=""
  local name short description key
  for name short description in "${_QFILE_PLACEHOLDERS[@]}"; do
    key="{${name}}"
    ph_lines+=$'\n'"  ${(r:11:)key} ${(r:6:)short} ${(r:19:)description} (e.g. ${values[$key]})"
  done

  _qlib_cli_help $fd "qfile each" "Batch command execution over matched files" \
    "qfile each [options] <globs> [--] <command...>" \
"
Options:
  -t, --tasks=<n>   Max parallel tasks (default: 1; use 0 or 'auto' for CPU count)
  -R, --recursive   Search directories recursively
  -a, --all         Include hidden dotfiles (excluded by default)
  -x, --fail-fast   Stop starting new tasks after the first failure
  -d, --dry-run     Print simulated commands without running them
  -h, --help        Show this help message

Placeholders:${ph_lines}

Note:
  If the command contains no placeholder, the file path is appended.
  Press <tab> after typing '{' to preview placeholders on live matches.

Examples:
  qfile each -t auto '*.png' qfile convert {} '{noext}.webp'
  qfile each -d -R '*.jpg,*.png' echo {name}"
}

__qfile_each_print() {
  emulate -L zsh
  local file="$1"
  local -i count=$2
  shift 2
  local -a raw_cmd=("${(@)argv[1,count]}")
  local -a exec_cmd=("${(@)argv[count+1,-1]}")
  local -A c
  _qlib_ansi_palette c 1

  local display="${c[green]}${(q)exec_cmd[1]}${c[reset]}" colour
  local -i i
  for (( i = 2; i <= $#exec_cmd; i++ )); do
    colour="${c[dim]}"
    [[ "${exec_cmd[i]}" != "${raw_cmd[i]:-}" ]] && colour="${c[cyan]}"
    display+=" ${colour}${(q)exec_cmd[i]}${c[reset]}"
  done

  print -r -- "  ${c[magenta]}target:${c[reset]} $file"
  print -r -- "  ${c[magenta]}run:   ${c[reset]} $display"
  print ""
}

__qfile_each() {
  emulate -L zsh
  setopt local_traps no_monitor extended_glob
  zmodload -F zsh/datetime p:EPOCHREALTIME 2>/dev/null

  local -a opt_help opt_dry opt_rec opt_all opt_failfast opt_tasks
  if ! zparseopts -D -F -- \
    h=opt_help       -help=opt_help \
    d=opt_dry        -dry-run=opt_dry \
    R=opt_rec        -recursive=opt_rec \
    a=opt_all        -all=opt_all \
    x=opt_failfast   -fail-fast=opt_failfast \
    t:=opt_tasks     -tasks:=opt_tasks; then
    __qfile_usage_each 2
    return 1
  fi

  if (( $#opt_help )); then
    __qfile_usage_each 1
    return 0
  fi

  local -a patterns rest
  __qfile_split_patterns "$@"
  local -a raw_cmd=("${rest[@]}")

  if (( ! $#patterns || ! $#raw_cmd )); then
    __qfile_usage_each 2
    return 1
  fi

  # Guard unquoted shell-expanded globs missing '--'
  if [[ -e "${patterns[1]}" && -e "${raw_cmd[1]}" ]] && ! whence -- "${raw_cmd[1]}" >/dev/null 2>&1; then
    __qfile_err each "'${raw_cmd[1]}' is a file, not a command — was the pattern expanded by the shell?"
    _qlib_cli_hint "quote the pattern (e.g. '*.png') or put '--' before the command"
    return 1
  fi

  local max_tasks="${${opt_tasks[-1]#=}:-1}"
  if [[ "$max_tasks" == (auto|0) ]]; then
    max_tasks="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null)"
    [[ "$max_tasks" == <1-> ]] || max_tasks=4
  elif [[ "$max_tasks" != <1-> ]]; then
    __qfile_err each "-t/--tasks requires a positive integer, 0, or 'auto'"
    return 1
  fi

  local -a reply
  __qfile_match_files $#opt_rec $#opt_all "${patterns[@]}"
  local -a files=("${reply[@]}")

  if (( ! $#files )); then
    _qlib_cli_info "qfile each" "no files matched '${patterns[1]}'${patterns[2]:+ (+$(( $#patterns - 1 )) more)}"
    return 0
  fi

  local -A c
  _qlib_ansi_palette c 1
  local -i dry_run=$#opt_dry fail_fast=$#opt_failfast
  local -i total=${#files} succeeded=0 failed=0 interrupted=0
  local -F t0=$EPOCHREALTIME

  if (( dry_run )); then
    local mode="sequential"
    (( max_tasks > 1 )) && mode="${max_tasks} parallel tasks"
    _qlib_cli_banner "qfile each Dry Run (${total} files, ${mode})"
    print ""
  elif (( max_tasks > 1 )); then
    _qlib_cli_info "qfile each" "processing ${total} file(s) across ${max_tasks} parallel tasks..."
    print ""
    local -x QFILE_EACH_PARALLEL=1
  fi

  local placeholder='[{][^{}]#[}]'
  local -A values
  local -a exec_cmd pids=()
  local file REPLY
  local sem_fifo="" sem_fd=""

  if (( ! dry_run && max_tasks > 1 )); then
    sem_fifo="${TMPDIR:-/tmp}/.qfile_pool.$$.${RANDOM}"
    mkfifo -- "$sem_fifo" || {
      __qfile_err each "failed to initialize parallel job pool"
      return 1
    }
    exec {sem_fd}<>"$sem_fifo"
    rm -f -- "$sem_fifo" 2>/dev/null
  fi

  local -A active_pids=()
  local MATCH=""
  local -i MBEGIN=0 MEND=0
  zmodload -F zsh/system p:sysparams 2>/dev/null

  trap '
    interrupted=1
    if (( $#active_pids )); then
      _qlib_cli_warn "qfile each" "interrupted — terminating active tasks..."
      builtin kill -TERM "${(@k)active_pids}" 2>/dev/null
      wait "${(@k)active_pids}" 2>/dev/null
    fi
  ' INT TERM

  local -i running=0 child_rc=0 done_pid=0
  {
    for file in "${files[@]}"; do
      (( interrupted )) && break
      (( fail_fast && failed > 0 )) && break

      __qfile_norm_path "$file"
      file="$REPLY"
      __qfile_placeholder_values "$file"

      exec_cmd=("${(@)raw_cmd//(#m)${~placeholder}/${values[$MATCH]-$MATCH}}")
      [[ "${(pj:\0:)exec_cmd}" == "${(pj:\0:)raw_cmd}" ]] && exec_cmd+=("$file")

      if (( dry_run )); then
        __qfile_each_print "$file" $#raw_cmd "${raw_cmd[@]}" "${exec_cmd[@]}"
      elif (( max_tasks == 1 )); then
        "${exec_cmd[@]}"
        child_rc=$?
        if (( child_rc == 0 )); then
          (( succeeded++ ))
        else
          (( failed++ ))
        fi
      else
        (
          local -i cpid=0
          trap '(( cpid )) && kill -TERM $cpid 2>/dev/null; print -r -- "${sysparams[pid]:-$$} 143" >&$sem_fd 2>/dev/null; exit 143' TERM INT
          "${exec_cmd[@]}" &
          cpid=$!
          wait $cpid
          local -i r=$?
          print -r -- "${sysparams[pid]:-$$} $r" >&$sem_fd
        ) &
        active_pids[$!]=1
        (( running++ ))

        while (( running >= max_tasks && ! interrupted )); do
          if IFS=' ' read -r -t 1 -u $sem_fd done_pid child_rc; then
            unset "active_pids[$done_pid]"
            (( running-- ))
            if (( child_rc == 0 )); then
              (( succeeded++ ))
            else
              (( failed++ ))
            fi
          else
            # Reap any worker that died unexpectedly so sem_fd can never deadlock
            local ap=""
            for ap in "${(@k)active_pids}"; do
              if ! kill -0 "$ap" 2>/dev/null; then
                wait "$ap" 2>/dev/null
                unset "active_pids[$ap]"
                (( running-- ))
                (( failed++ ))
              fi
            done
          fi
        done
      fi
    done

    # Drain remaining parallel workers safely (deadlock-proof)
    while (( running > 0 && ! interrupted )); do
      if IFS=' ' read -r -t 1 -u $sem_fd done_pid child_rc; then
        unset "active_pids[$done_pid]"
        (( running-- ))
        if (( child_rc == 0 )); then
          (( succeeded++ ))
        else
          (( failed++ ))
        fi
      else
        local ap=""
        for ap in "${(@k)active_pids}"; do
          if ! kill -0 "$ap" 2>/dev/null; then
            wait "$ap" 2>/dev/null
            unset "active_pids[$ap]"
            (( running-- ))
            (( failed++ ))
          fi
        done
      fi
    done
    (( $#active_pids )) && wait "${(@k)active_pids}" 2>/dev/null
  } always {
    [[ -n "$sem_fd" ]] && exec {sem_fd}<&- 2>/dev/null
    [[ -n "$sem_fifo" ]] && rm -f -- "$sem_fifo" 2>/dev/null
  }

  (( interrupted )) && return 130
  (( dry_run )) && return 0

  local -F elapsed=$(( EPOCHREALTIME - t0 ))
  _qlib_cli_fmt_duration "$elapsed"
  local dur="$REPLY"

  if (( failed > 0 )); then
    __qfile_err each "${failed} of $(( succeeded + failed )) task(s) failed (${dur})"
    return 1
  fi
  if (( max_tasks > 1 || total > 1 )); then
    _qlib_cli_ok "${succeeded}/${total} done ${c[dim]}in ${dur}${c[reset]}"
  fi
  return 0
}

##
## qfile — Media Backend (ffmpeg / ImageMagick)
##

__qfile_backend_for() {
  emulate -L zsh
  local file kind="image"
  for file in "$1" "$2"; do
    __qfile_kind "$file"
    [[ "$REPLY" != "image" ]] && kind="ffmpeg"
  done

  if [[ "$kind" == "ffmpeg" ]]; then
    REPLY="ffmpeg"
  elif (( $+commands[magick] )); then
    REPLY="magick"
  else
    REPLY="convert"
  fi

  if (( ! $+commands[$REPLY] )); then
    __qfile_err "" "'${REPLY/convert/magick\/convert}' is required but not installed"
    return 1
  fi
}

__qfile_backend_run() {
  emulate -L zsh
  setopt local_traps
  local backend="$1" file_in="$2" file_out="$3"
  shift 3

  # Normalize relative paths so leading '-' or embedded ':' never act as flags/protocols
  local REPLY=""
  __qfile_norm_path "$file_in";  local safe_in="$REPLY"
  __qfile_norm_path "$file_out"; local safe_out="$REPLY"

  local -i exit_code=0
  trap 'rm -f -- "$safe_out" 2>/dev/null; return 130' INT TERM HUP

  if [[ "$backend" == "ffmpeg" ]]; then
    local -a flags=(-hide_banner -loglevel error)
    [[ -z "${QFILE_EACH_PARALLEL:-}" ]] && flags+=(-stats)
    ffmpeg "${flags[@]}" -i "$safe_in" "$@" "$safe_out" </dev/null
    exit_code=$?
  else
    "$backend" "$safe_in" "$@" "$safe_out"
    exit_code=$?
  fi

  (( exit_code )) && [[ -f "$safe_out" ]] && rm -f -- "$safe_out" 2>/dev/null
  return $exit_code
}

##
## qfile convert — Media Converter
##
__qfile_usage_convert() {
  local -i fd=${1:-1}
  _qlib_cli_help $fd "qfile convert" "Convert images, video, or audio via ffmpeg / ImageMagick" \
    "qfile convert [options] <input_file> <output_file> [--] [backend_args...]" \
"
Options:
  --rm, -rm   Delete the input file upon successful conversion
  -h, --help  Show this help message

Note:
  Extra arguments after <output_file> are passed directly to ffmpeg or magick.

Examples:
  qfile convert clip.mov clip.mp4 -crf 22
  qfile convert --rm photo.png photo.webp -quality 85"
}

__qfile_convert() {
  emulate -L zsh

  # Parse only leading flags (stop at first positional arg or '--' so backend flags pass through)
  local -i saw_rm=0
  while (( $# > 0 )); do
    case "$1" in
      --) shift; break ;;
      -rm|--rm) saw_rm=1; shift ;;
      -h|--help) __qfile_usage_convert 1; return 0 ;;
      -*)
        __qfile_err convert "unknown option '$1'"
        __qfile_usage_convert 2
        return 1
        ;;
      *) break ;;
    esac
  done

  if (( $# < 2 )); then
    __qfile_usage_convert 2
    return 1
  fi

  local file_in="$1" file_out="$2"
  shift 2
  [[ "${1:-}" == "--" ]] && shift

  if [[ ! -f "$file_in" ]]; then
    __qfile_err convert "input file '$file_in' does not exist"
    return 1
  elif [[ "${file_in:a}" == "${file_out:a}" ]]; then
    __qfile_err convert "input and output paths must be different"
    return 1
  elif [[ -e "$file_out" ]]; then
    __qfile_err convert "output file '$file_out' already exists"
    return 1
  fi

  local REPLY
  __qfile_backend_for "$file_in" "$file_out" || return 1
  local backend="$REPLY"

  __qfile_file_size "$file_in"; local -i size_before=$REPLY

  local -A c
  _qlib_ansi_palette c 1
  _qlib_cli_step "$backend" "${file_in:t} ${c[dim]}${c[arrow]}${c[reset]} ${file_out:t}"

  if ! __qfile_backend_run "$backend" "$file_in" "$file_out" "$@"; then
    __qfile_err convert "conversion failed"
    return 1
  fi

  __qfile_file_size "$file_out"; local -i size_after=$REPLY
  __qfile_size_delta $size_before $size_after
  local delta="$REPLY"

  if (( ! saw_rm )); then
    _qlib_cli_ok "${delta}"
  elif rm -f -- "$file_in"; then
    _qlib_cli_ok "${delta} ${c[dim]}(deleted ${file_in:t})${c[reset]}"
  else
    _qlib_cli_warn "qfile convert" "converted, but failed to delete original '${file_in:t}'"
  fi
}

##
## qfile — Shared Single-File Transform (compress / resize / strip)
##
__qfile_transform() {
  emulate -L zsh
  setopt local_traps

  local cmd="$1" file="$3" suffix="$4" summary="$5"
  local -i replace=$2
  shift 5

  if [[ ! -f "$file" ]]; then
    __qfile_err "$cmd" "file '$file' not found"
    return 1
  fi
  if (( replace )) && [[ -L "$file" ]]; then
    file="${file:A}"
  fi

  local ext="${file:e}"
  local file_out
  if (( replace )); then
    file_out="${file:h}/.qfile_tmp_${$}_${RANDOM}${ext:+.${ext}}"
  elif [[ -n "$ext" ]]; then
    file_out="${file:r}_${suffix}.${ext}"
  else
    file_out="${file}_${suffix}"
  fi

  if (( replace )); then
    rm -f -- "$file_out" 2>/dev/null
  elif [[ -e "$file_out" ]]; then
    __qfile_err "$cmd" "output file '$file_out' already exists"
    return 1
  fi

  local REPLY
  __qfile_backend_for "$file" "$file_out" || return 1
  local backend="$REPLY"

  __qfile_file_size "$file"; local -i size_before=$REPLY

  local -A c
  _qlib_ansi_palette c 1
  if (( replace )); then
    _qlib_cli_step "$cmd" "${file:t} ${c[dim]}(${summary}, in-place)${c[reset]}"
  else
    _qlib_cli_step "$cmd" "${file:t} ${c[dim]}${c[arrow]}${c[reset]} ${file_out:t} ${c[dim]}(${summary})${c[reset]}"
  fi

  local -i ok=0
  trap 'rm -f -- "$file_out" 2>/dev/null; return 130' INT TERM HUP
  {
    if __qfile_backend_run "$backend" "$file" "$file_out" "$@"; then
      ok=1
    fi
  } always {
    (( ! ok )) && rm -f -- "$file_out" 2>/dev/null
  }

  if (( ! ok )); then
    __qfile_err "$cmd" "${cmd} failed"
    return 1
  fi

  __qfile_file_size "$file_out"; local -i size_after=$REPLY
  __qfile_size_delta $size_before $size_after
  local delta="$REPLY"

  if (( replace )); then
    mv -f -- "$file_out" "$file" || {
      __qfile_err "$cmd" "failed to overwrite '$file'"
      return 1
    }
    _qlib_cli_ok "${delta} ${c[dim]}(overwrote original)${c[reset]}"
  else
    _qlib_cli_ok "${delta}"
  fi
}

##
## qfile compress — Image / Video / Audio Compression
##
__qfile_usage_compress() {
  local -i fd=${1:-1}
  _qlib_cli_help $fd "qfile compress" "Compress an image, video, or audio file" \
    "qfile compress [-r|--replace] <file> <quality>" \
"
Options:
  -r, --replace   Overwrite the original file in place
  -h, --help      Show this help message

Quality Scales (note image vs video are inverted!):
  Image:  1-100  (higher = better, e.g. 85)
  Video:  0-51   (CRF, lower = better, e.g. 23)
  Audio:  bitrate (128k, 192k, 320k) or VBR (v0-v9)

Examples:
  qfile compress photo.jpg 80
  qfile compress -r clip.mp4 24
  qfile compress song.wav 192k"
}

__qfile_compress() {
  emulate -L zsh
  setopt extended_glob

  local -a opt_help opt_rep
  if ! zparseopts -D -E -F -- \
    h=opt_help -help=opt_help \
    r=opt_rep  -replace=opt_rep; then
    __qfile_usage_compress 2
    return 1
  fi
  [[ "${1:-}" == "--" ]] && shift

  if (( $#opt_help )); then
    __qfile_usage_compress 1
    return 0
  fi

  if (( $# != 2 )); then
    if (( $# > 2 )); then
      __qfile_err compress "expected 1 file and 1 quality value (got $# args)"
      _qlib_cli_hint "for multiple files, use: qfile each '*.jpg' qfile compress {} 80"
    else
      __qfile_usage_compress 2
    fi
    return 1
  fi

  local file="$1" quality="$2" REPLY
  __qfile_kind "$file"
  local kind="$REPLY"
  local -a bargs=()

  case "$kind" in
    image)
      if [[ "$quality" != <1-100> ]]; then
        __qfile_err compress "image quality must be 1-100 (higher = better), got '$quality'"
        return 1
      fi
      bargs=(-auto-orient -quality "$quality")
      ;;
    video)
      if [[ "$quality" != <0-51> ]]; then
        __qfile_err compress "video CRF quality must be 0-51 (lower = better), got '$quality'"
        return 1
      fi
      bargs=(-crf "$quality" -pix_fmt yuv420p -movflags +faststart)
      ;;
    audio)
      if [[ "$quality" == (#i)<32-512>k ]]; then
        bargs=(-b:a "${quality:l}")
      elif [[ "$quality" == (#i)v<0-9> ]]; then
        bargs=(-q:a "${quality[2]}")
      else
        __qfile_err compress "audio quality must be a bitrate (e.g. 128k, 192k) or VBR (v0-v9), got '$quality'"
        return 1
      fi
      ;;
  esac

  __qfile_transform compress $#opt_rep "$file" "$quality" "quality: $quality" "${bargs[@]}"
}

##
## qfile resize — Image / Video Resizing
##
__qfile_usage_resize() {
  local -i fd=${1:-1}
  _qlib_cli_help $fd "qfile resize" "Resize an image or video while preserving aspect ratio" \
    "qfile resize [-r|--replace] <file> <size>" \
"
Options:
  -r, --replace   Overwrite the original file in place
  -h, --help      Show this help message

Sizes (aspect ratio is always preserved):
  50%             Scale by a percentage
  720p            Scale to a height (same as x720)
  1280x           Scale to a width
  x720            Scale to a height
  1280x720        Fit within width x height

Examples:
  qfile resize hero.png 50%
  qfile resize -r demo.mp4 720p"
}

__qfile_resize_args() {
  emulate -L zsh
  setopt extended_glob

  local kind="$1" size="$2" width="" height="" percent=""
  case "$size" in
    <1->%)      percent="${size%\%}" ;;
    <1->p)      height="${size%p}" ;;
    <1->x)      width="${size%x}" ;;
    x<1->)      height="${size#x}" ;;
    <1->x<1->)  width="${size%x*}" height="${size#*x}" ;;
    *)          return 1 ;;
  esac

  if [[ "$kind" == "image" ]]; then
    if [[ -n "$percent" ]]; then
      reply=(-auto-orient -resize "${percent}%")
    else
      reply=(-auto-orient -resize "${width}x${height}")
    fi
    return 0
  fi

  local filter
  if [[ -n "$percent" ]]; then
    filter="scale=trunc(iw*${percent}/200)*2:trunc(ih*${percent}/200)*2"
  elif [[ -n "$width" && -n "$height" ]]; then
    filter="scale=${width}:${height}:force_original_aspect_ratio=decrease:force_divisible_by=2"
  else
    filter="scale=${width:--2}:${height:--2}"
  fi
  reply=(-vf "$filter" -pix_fmt yuv420p -movflags +faststart)
}

__qfile_resize() {
  emulate -L zsh

  local -a opt_help opt_rep
  if ! zparseopts -D -E -F -- \
    h=opt_help -help=opt_help \
    r=opt_rep  -replace=opt_rep; then
    __qfile_usage_resize 2
    return 1
  fi
  [[ "${1:-}" == "--" ]] && shift

  if (( $#opt_help )); then
    __qfile_usage_resize 1
    return 0
  fi

  if (( $# != 2 )); then
    if (( $# > 2 )); then
      __qfile_err resize "expected 1 file and 1 size value (got $# args)"
      _qlib_cli_hint "for multiple files, use: qfile each '*.png' qfile resize {} 50%"
    else
      __qfile_usage_resize 2
    fi
    return 1
  fi

  local file="$1" size="$2" REPLY
  __qfile_kind "$file"
  if [[ "$REPLY" == "audio" ]]; then
    __qfile_err resize "'$file' is an audio file and cannot be resized"
    return 1
  fi

  local -a reply
  if ! __qfile_resize_args "$REPLY" "$size"; then
    __qfile_err resize "unknown size '$size' (expected e.g. 50%, 720p, 1280x, x720, 1280x720)"
    return 1
  fi

  __qfile_transform resize $#opt_rep "$file" "${size//\%/pct}" "size: $size" "${reply[@]}"
}

##
## qfile strip — Metadata Removal (EXIF / GPS / Container Tags)
##
__qfile_usage_strip() {
  local -i fd=${1:-1}
  _qlib_cli_help $fd "qfile strip" "Strip EXIF, GPS & container metadata from media files" \
    "qfile strip [-r|--replace] <file>" \
"
Options:
  -r, --replace   Overwrite the original file in place
  -h, --help      Show this help message

Examples:
  qfile strip photo.jpg
  qfile strip -r clip.mp4"
}

__qfile_strip() {
  emulate -L zsh

  local -a opt_help opt_rep
  if ! zparseopts -D -E -F -- \
    h=opt_help -help=opt_help \
    r=opt_rep  -replace=opt_rep; then
    __qfile_usage_strip 2
    return 1
  fi
  [[ "${1:-}" == "--" ]] && shift

  if (( $#opt_help )); then
    __qfile_usage_strip 1
    return 0
  fi

  if (( $# != 1 )); then
    __qfile_usage_strip 2
    return 1
  fi

  local file="$1" REPLY
  __qfile_kind "$file"
  if [[ "$REPLY" == "image" ]]; then
    __qfile_transform strip $#opt_rep "$file" "stripped" "strip metadata" -auto-orient -strip
  else
    __qfile_transform strip $#opt_rep "$file" "stripped" "strip metadata" -map_metadata -1 -c copy
  fi
}

##
## qfile rename — Collision-Safe & Cycle-Safe Batch Rename (with --undo)
##
__qfile_usage_rename() {
  local -i fd=${1:-1}
  _qlib_cli_help $fd "qfile rename" "Collision-safe, cycle-safe batch rename with undo" \
    "qfile rename [options] <globs> [--] <template>
qfile rename --undo [-d|--dry-run]" \
"
Options:
  -R, --recursive   Search directories recursively
  -a, --all         Include hidden dotfiles (excluded by default)
  -d, --dry-run     Preview renames without modifying files
      --undo        Reverse the most recent 'qfile rename' operation
  -h, --help        Show this help message

Template Placeholders:
  Supports all 'qfile each' placeholders ({name}, {stem}, {ext}, {lower}, {slug}...)
  plus {n} — zero-padded counter (01, 02, ...).

Safety:
  Refuses to run if two files collide or a target exists outside the rename set.
  Chain/cycle renames (e.g. 01->02, 02->03) are handled safely in two phases.

Examples:
  qfile rename '*.png' 'shot-{n}.{ext}'
  qfile rename -d '*.JPG' '{slug}.jpg'
  qfile rename --undo"
}

__qfile_rename_undo_file() {
  _qlib_cache_dir qfile
  REPLY="${REPLY}/last_rename.tsv"
}

# Executes a validated list of parallel (sources, targets) pairs safely,
# using a two-phase temp rename when any target overlaps a source (cycles/chains).
__qfile_rename_exec() {
  emulate -L zsh
  zmodload -F zsh/files b:zf_mv b:zf_mkdir 2>/dev/null

  local -i dry_run=$1 save_undo=$2
  shift 2
  local -i half=$(( $# / 2 ))
  local -a sources=("${(@)argv[1,half]}")
  local -a targets=("${(@)argv[half+1,-1]}")

  local -A c
  _qlib_ansi_palette c 1

  # Compute max source width for clean column alignment
  local -i max_w=0 i
  for (( i = 1; i <= half; i++ )); do
    (( ${#sources[i]} > max_w )) && max_w=${#sources[i]}
  done
  (( max_w > 50 )) && max_w=50

  (( dry_run )) && _qlib_cli_banner "qfile rename Dry Run (${half} files)"

  # Detect whether any target overlaps with any source (chain or cycle)
  local -A src_set=()
  for (( i = 1; i <= half; i++ )); do
    src_set[${sources[i]:a}]=1
  done
  local -i need_two_phase=0
  for (( i = 1; i <= half; i++ )); do
    if [[ -n "${src_set[${targets[i]:a}]:-}" ]]; then
      need_two_phase=1
      break
    fi
  done

  for (( i = 1; i <= half; i++ )); do
    print -r -- "  ${(r:max_w:)sources[i]} ${c[dim]}${c[arrow]}${c[reset]} ${c[cyan]}${targets[i]}${c[reset]}"
  done
  (( dry_run )) && return 0

  local -a temps=()
  local -A dir_done=()
  local undo_data=""

  if (( need_two_phase )); then
    for (( i = 1; i <= half; i++ )); do
      local tmp="${sources[i]:h}/.qfile_rn_${$}_${RANDOM}_${i}"
      temps+=("$tmp")
      if (( $+builtins[zf_mv] )); then
        zf_mv -- "${sources[i]}" "$tmp"
      else
        command mv -- "${sources[i]}" "$tmp"
      fi || {
        # Roll back already-staged files on failure
        local -i j
        for (( j = 1; j < i; j++ )); do
          command mv -- "${temps[j]}" "${sources[j]}" 2>/dev/null
        done
        __qfile_err rename "failed moving '${sources[i]}' to staging path (rolled back)"
        return 1
      }
    done
    for (( i = 1; i <= half; i++ )); do
      local dir="${targets[i]:h}"
      if [[ -z "${dir_done[$dir]:-}" ]]; then
        _qlib_cache_mkdir "$dir" || {
          (( save_undo )) && [[ -n "$undo_data" ]] && { local REPLY; __qfile_rename_undo_file; _qlib_cache_write_atomic "$REPLY" "$undo_data"; }
          return 1
        }
        dir_done[$dir]=1
      fi
      if (( $+builtins[zf_mv] )); then
        zf_mv -- "${temps[i]}" "${targets[i]}"
      else
        command mv -- "${temps[i]}" "${targets[i]}"
      fi || {
        (( save_undo )) && [[ -n "$undo_data" ]] && { local REPLY; __qfile_rename_undo_file; _qlib_cache_write_atomic "$REPLY" "$undo_data"; }
        __qfile_err rename "failed moving staged file to '${targets[i]}'"
        return 1
      }
      undo_data+="${targets[i]:a}"$'\t'"${sources[i]:a}"$'\n'
    done
  else
    for (( i = 1; i <= half; i++ )); do
      local dir="${targets[i]:h}"
      if [[ -z "${dir_done[$dir]:-}" ]]; then
        _qlib_cache_mkdir "$dir" || {
          (( save_undo )) && [[ -n "$undo_data" ]] && { local REPLY; __qfile_rename_undo_file; _qlib_cache_write_atomic "$REPLY" "$undo_data"; }
          return 1
        }
        dir_done[$dir]=1
      fi
      if (( $+builtins[zf_mv] )); then
        zf_mv -- "${sources[i]}" "${targets[i]}"
      else
        command mv -- "${sources[i]}" "${targets[i]}"
      fi || {
        (( save_undo )) && [[ -n "$undo_data" ]] && { local REPLY; __qfile_rename_undo_file; _qlib_cache_write_atomic "$REPLY" "$undo_data"; }
        __qfile_err rename "failed to rename '${sources[i]}', stopping"
        return 1
      }
      undo_data+="${targets[i]:a}"$'\t'"${sources[i]:a}"$'\n'
    done
  fi

  if (( save_undo )); then
    local REPLY
    __qfile_rename_undo_file
    _qlib_cache_write_atomic "$REPLY" "$undo_data"
  fi

  _qlib_cli_ok "renamed ${half} file(s)"
}

__qfile_rename() {
  emulate -L zsh
  setopt extended_glob

  local -a opt_help opt_dry opt_rec opt_all opt_undo
  if ! zparseopts -D -E -F -- \
    h=opt_help  -help=opt_help \
    d=opt_dry   -dry-run=opt_dry \
    R=opt_rec   -recursive=opt_rec \
    a=opt_all   -all=opt_all \
    -undo=opt_undo; then
    __qfile_usage_rename 2
    return 1
  fi

  if (( $#opt_help )); then
    __qfile_usage_rename 1
    return 0
  fi

  if (( $#opt_undo )); then
    local REPLY
    __qfile_rename_undo_file
    local undo_file="$REPLY"
    if [[ ! -r "$undo_file" ]]; then
      __qfile_err rename "no previous rename recorded to undo"
      return 1
    fi
    local -a sources=() targets=()
    local s t
    while IFS=$'\t' read -r s t; do
      [[ -z "$s" || -z "$t" ]] && continue
      if [[ ! -e "$s" ]]; then
        __qfile_err rename "cannot undo: '$s' no longer exists"
        return 1
      fi
      sources+=("$s")
      targets+=("$t")
    done < "$undo_file"

    if (( ! $#sources )); then
      __qfile_err rename "undo log is empty"
      return 1
    fi

    # Validate undo destinations so we never silently overwrite newly created files
    local -A undo_srcs=()
    local -i ui
    for (( ui = 1; ui <= $#sources; ui++ )); do
      undo_srcs[${sources[ui]:a}]=1
    done
    for (( ui = 1; ui <= $#targets; ui++ )); do
      if [[ ( -e "${targets[ui]}" || -L "${targets[ui]}" ) && ! "${targets[ui]}" -ef "${sources[ui]}" && -z "${undo_srcs[${targets[ui]:a}]:-}" ]]; then
        __qfile_err rename "cannot undo: '${targets[ui]}' already exists"
        return 1
      fi
    done

    __qfile_rename_exec $#opt_dry 0 "${sources[@]}" "${targets[@]}" || return 1
    (( ! $#opt_dry )) && _qlib_cache_remove "$undo_file"
    return 0
  fi

  local -a patterns rest
  __qfile_split_patterns "$@"

  if (( ! $#patterns || $#rest != 1 )); then
    if (( $#rest > 1 )) && [[ -e "${patterns[1]}" && -e "${rest[1]}" ]]; then
      __qfile_err rename "multiple arguments after pattern — was the glob expanded by the shell?"
      _qlib_cli_hint "quote the pattern (e.g. '*.png') or put '--' before the template"
      return 1
    fi
    __qfile_usage_rename 2
    return 1
  fi
  local template="${rest[1]}"

  local -a reply
  __qfile_match_files $#opt_rec $#opt_all "${patterns[@]}"
  local -a files=("${reply[@]}")

  if (( ! $#files )); then
    _qlib_cli_info "qfile rename" "no files matched '${patterns[1]}'${patterns[2]:+ (+$(( $#patterns - 1 )) more)}"
    return 0
  fi

  local placeholder='[{][^{}]#[}]'
  local -a sources=() targets=()
  local -A values claimed=() claimed_ci=() moving_sources=()
  local -i n=0 width=${#${#files}} is_darwin=0
  [[ "$OSTYPE" == darwin* ]] && is_darwin=1
  local file target key_exact key_ci REPLY MATCH=""
  local -i MBEGIN=0 MEND=0

  # Pass 1: compute target for every file & register unchanged files in claimed so no
  # moving file can ever silently overwrite an unchanged matched file!
  for file in "${files[@]}"; do
    __qfile_norm_path "$file"
    file="$REPLY"
    __qfile_placeholder_values "$file"
    values+=( '{n}' "${(l:width::0:)$(( ++n ))}" )

    target="${template//(#m)${~placeholder}/${values[$MATCH]-$MATCH}}"
    [[ "$template" == */* ]] || target="${file:h}/$target"

    key_exact="${target:a}"
    key_ci="${key_exact:l}"

    if [[ "$key_exact" == "${file:a}" ]]; then
      claimed[$key_exact]="$file"
      (( is_darwin )) && claimed_ci[$key_ci]="$file"
      continue
    fi

    if [[ -n "${claimed[$key_exact]:-}" ]]; then
      __qfile_err rename "'${claimed[$key_exact]}' and '$file' would both map to '$target'"
      return 1
    fi
    if (( is_darwin )) && [[ -n "${claimed_ci[$key_ci]:-}" && ! "${claimed_ci[$key_ci]}" -ef "$file" ]]; then
      __qfile_err rename "'${claimed_ci[$key_ci]}' and '$file' collide (case-insensitive) at '$target'"
      return 1
    fi

    claimed[$key_exact]="$file"
    (( is_darwin )) && claimed_ci[$key_ci]="$file"
    moving_sources[${file:a}]=1
    sources+=("$file")
    targets+=("$target")
  done

  if (( ! $#sources )); then
    _qlib_cli_info "qfile rename" "nothing to rename"
    return 0
  fi

  # Pass 2: verify no moving target clobbers an existing file/symlink outside moving_sources
  local -i si
  for (( si = 1; si <= $#sources; si++ )); do
    file="${sources[si]}"
    target="${targets[si]}"
    if [[ ( -e "$target" || -L "$target" ) && ! "$target" -ef "$file" && -z "${moving_sources[${target:a}]:-}" ]]; then
      __qfile_err rename "'$target' already exists (renaming '$file')"
      return 1
    fi
  done

  __qfile_rename_exec $#opt_dry 1 "${sources[@]}" "${targets[@]}"
}

##
## qfile — Zsh Completions
##

_qfile_media_files() {
  _files -g "*.(#i)(${(j:|:)@})(-.)"
}

_qfile_each_parse() {
  local -i i recursive=0 all=0
  local pattern=""
  for (( i = 1; i <= $#; i++ )); do
    case "${argv[i]}" in
      -R|--recursive) recursive=1 ;;
      -a|--all)       all=1 ;;
      -t|--tasks)     (( i++ )) ;;
      -[!-]*)
        [[ "${argv[i]}" == *R* ]] && recursive=1
        [[ "${argv[i]}" == *a* ]] && all=1
        ;;
      -*)             ;;
      *)              pattern="${(Q)argv[i]}" 2>/dev/null || pattern="${argv[i]}"; break ;;
    esac
  done
  reply=("$pattern" $recursive $all)
}

# Suggests globs for extensions in the current directory (capped depth/count on -R
# so zsh-autocomplete never stalls in huge directory trees).
_qfile_each_patterns() {
  emulate -L zsh
  setopt extended_glob
  compset -P '*,'

  local -a reply
  _qfile_each_parse "${(@)_qfile_words[2,-1]}"
  local -i recursive=$reply[2] all=$reply[3]

  local -a found=()
  if (( recursive )); then
    # Cap scan to depth <= 3 and skip heavy build/VCS dirs
    local -a pats=('*.*' '(*~(.git|node_modules|.venv|target))/*.*' '(*~(.git|node_modules|.venv|target))/(*~(.git|node_modules|.venv|target))/*.*')
    local p
    for p in "${pats[@]}"; do
      if (( all )); then
        found+=( ${~p}(-DN.[1,200]) )
      else
        found+=( ${~p}(-N.[1,200]) )
      fi
      (( $#found >= 400 )) && break
    done
  else
    if (( all )); then
      found=( *.*(-DN.[1,400]) )
    else
      found=( *.*(-N.[1,400]) )
    fi
  fi

  local -A counts=()
  local file
  for file in "${found[@]}"; do
    [[ "${file:t}" == .[^.]# ]] || (( counts[${file:e}]++ ))
  done

  local -a globs=()
  local ext
  for ext in "${(@k)counts}"; do
    globs+=( "${(l:6::0:)counts[$ext]} *.${ext}" )
  done
  globs=("${(@)${(@On)globs}#* }")

  if (( ! $#globs )); then
    _message -e patterns 'pattern (comma-separated), e.g. *.png,*.jpg'
    return 1
  fi

  local -a display=()
  local glob
  for glob in "${globs[@]}"; do
    display+=( "${(r:14:)glob} ${counts[${glob#\*.}]} file(s)" )
  done

  local -a expl
  _description -V patterns expl 'pattern (comma-separated)'
  _qlib_comp_list_colours patterns 15 "$_QLIB_COMP_COLOUR_NAME" "$_QLIB_COMP_COLOUR_DIM"
  compadd "$expl[@]" -qS, -ld display -a globs
}

_qfile_each_placeholders() {
  local -a reply
  _qfile_each_parse "${(@)_qfile_words[2,-1]}"
  if [[ -n "$reply[1]" ]]; then
    __qfile_match_files $reply[2] $reply[3] "$reply[1]"
  else
    reply=()
  fi

  local -a visible=("${(@)reply:#(|*/).[^/]#}")
  local sample="${visible[1]:-${reply[1]:-My Photo.png}}"
  local REPLY
  __qfile_norm_path "$sample"
  sample="$REPLY"

  local -A values
  __qfile_placeholder_values "$sample"

  # Inspect PREFIX (handles both bare {na and quoted 'foo/{na)
  local open="{" check_word="${PREFIX:-${words[CURRENT]}}"
  if [[ "$check_word" == *\{[^{}]# ]]; then
    local typed="${check_word##*\{}"
    IPREFIX+="${PREFIX%${(b)typed}}"
    PREFIX="$typed"
    open=""
  fi

  # Guard narrow panes (COLUMNS <= 44)
  local -i max_preview=$(( COLUMNS > 48 ? COLUMNS - 40 : 8 ))
  local -a matches=() display=()
  local name short description key preview

  for name short description in "${_QFILE_PLACEHOLDERS[@]}"; do
    key="{${name}}"
    preview="${(D)values[$key]}"
    (( ${#preview} > max_preview )) && preview="…${preview[-(max_preview - 1),-1]}"
    matches+=( "${open}${name}}" )
    display+=( "${(r:11:)key} ${(r:5:)short} ${(r:18:)description} ${preview}" )
  done

  if [[ "${1:-}" == "counter" ]]; then
    matches+=( "${open}n}" )
    display+=( "${(r:11:):-{n\}} ${(r:5:):-} ${(r:18:):-Counter} 01, 02, ..." )
  fi

  local -a expl
  _description -V placeholders expl "placeholder (for ${sample})"
  expl=("${(@)expl/#%placeholders/expansions}")

  _qlib_comp_list_colours expansions 12 "$_QLIB_COMP_COLOUR_NAME" 6 "$_QLIB_COMP_COLOUR_DIM" 19 0 "$_QLIB_COMP_COLOUR_VALUE"
  compadd "$expl[@]" -Q -S '' -ld display -a matches
}

_qfile_each_command() {
  local -i ret=1

  if [[ "${PREFIX:-${words[CURRENT]}}" == *\{[^{}]# ]]; then
    _qfile_each_placeholders
    return
  fi

  (( CURRENT > 1 )) && _qfile_each_placeholders && ret=0

  # Save & restore _path_files body without clobbering plugin wrappers
  local saved_pf="${functions[_path_files]:-}"
  {
    _path_files() { return 1 }
    _normal && ret=0
  } always {
    if [[ -n "$saved_pf" ]]; then
      functions[_path_files]="$saved_pf"
    else
      unfunction _path_files 2>/dev/null
      autoload -Uz _path_files
    fi
  }
  return ret
}

_qfile_rename_template() {
  _qfile_each_placeholders counter
}

_qfile_resize_size() {
  _qlib_comp_values sizes 'size (aspect ratio preserved)' \
    '50%:half the size' \
    '720p:720 high' \
    '1080p:1080 high' \
    '1280x:1280 wide' \
    '1920x1080:fit within 1920 by 1080'
}

_qfile_convert_output() {
  local input="${(Q)1}" REPLY
  local -i ret=1

  if [[ -n "$input" ]]; then
    __qfile_kind "$input"
    local -a exts
    case "$REPLY" in
      video) exts=(mp4 webm mkv mov gif mp3 m4a opus) ;;
      audio) exts=(mp3 m4a opus flac wav ogg) ;;
      image) exts=(webp jpg png avif gif) ;;
    esac

    local -a outputs=()
    local ext
    for ext in "${exts[@]}"; do
      [[ "$ext" == "${input:e:l}" || -e "${input:r}.$ext" ]] && continue
      outputs+=( "${input:r}.$ext" )
    done

    local -a expl
    _description -V outputs expl 'output file'
    (( $#outputs )) && compadd "$expl[@]" -f -a outputs && ret=0
  fi

  _files && ret=0
  return ret
}

_qfile_convert_backend() {
  local REPLY
  __qfile_backend_for "${(Q)1}" "${(Q)2}" 2>/dev/null
  local backend="$REPLY" flag="${words[CURRENT-1]}"

  if [[ "$backend" == "ffmpeg" ]]; then
    case "$flag" in
      -crf)    _qlib_comp_values vals "value for $flag" '18:visually lossless' '23:default' '28:smaller file' '32:low quality' ;;
      -preset) _qlib_comp_values vals "value for $flag" ultrafast superfast veryfast faster fast medium slow slower veryslow ;;
      -c:v)    _qlib_comp_values vals "value for $flag" 'libx264:H.264' 'libx265:H.265/HEVC' 'libvpx-vp9:VP9' 'libaom-av1:AV1' 'copy:keep as is' ;;
      -c:a)    _qlib_comp_values vals "value for $flag" 'aac:AAC' 'libopus:Opus' 'libmp3lame:MP3' 'flac:FLAC' 'copy:keep as is' ;;
      -b:v)    _qlib_comp_values vals "value for $flag" 500k 1M 2M 4M 8M ;;
      -b:a)    _qlib_comp_values vals "value for $flag" 96k 128k 192k 256k 320k ;;
      -r)      _qlib_comp_values vals "value for $flag" 24 30 60 ;;
      -vf)     _qlib_comp_values vals "value for $flag" 'scale=1280\:-2:720p' 'scale=1920\:-2:1080p' 'fps=30:30 fps' ;;
      -ss|-t)  _message -e values 'time (e.g. 90 or 00:01:30)' ;;
      *)       _qlib_comp_values flags 'ffmpeg argument' \
                 '-crf:quality, lower is better (18-32)' \
                 '-preset:encoding speed vs size' \
                 '-c\:v:video codec' \
                 '-c\:a:audio codec' \
                 '-b\:v:video bitrate' \
                 '-b\:a:audio bitrate' \
                 '-vf:video filter' \
                 '-r:frame rate' \
                 '-ss:start time' \
                 '-t:duration' \
                 '-an:drop audio' \
                 '-vn:drop video' ;;
    esac
  else
    case "$flag" in
      -quality) _qlib_comp_values vals "value for $flag" '95:near lossless' '85:good default' '75:smaller file' '60:low quality' ;;
      -resize)  _qlib_comp_values vals "value for $flag" '50%:half the size' '1920x:1920 wide' '1280x:1280 wide' '640x:640 wide' ;;
      -rotate)  _qlib_comp_values vals "value for $flag" 90 180 270 ;;
      *)        _qlib_comp_values flags 'magick argument' \
                  '-quality:compression quality (1-100)' \
                  '-resize:resize (e.g. 50% or 1280x)' \
                  '-strip:remove metadata' \
                  '-rotate:rotate by degrees' \
                  '-auto-orient:apply EXIF orientation' \
                  '-flatten:flatten transparency' ;;
    esac
  fi
}

_qfile_compress_quality() {
  local REPLY
  __qfile_kind "${(Q)1}"

  case "$REPLY" in
    video)
      _qlib_comp_values quality 'video CRF (0-51, lower is better)' \
        '18:visually lossless' '23:default' '28:smaller file' '32:low quality'
      ;;
    audio)
      _qlib_comp_values quality 'audio bitrate / VBR' \
        '320k:transparent' '192k:high quality' '128k:standard' 'v2:VBR high' 'v4:VBR medium'
      ;;
    *)
      _qlib_comp_values quality 'image quality (1-100, higher is better)' \
        '95:near lossless' '85:good default' '75:smaller file' '60:low quality'
      ;;
  esac
}

_qfile() {
  local context state state_descr line
  typeset -A opt_args

  _arguments -C \
    '(- *)'{-h,--help}'[Show usage]' \
    '1: :->cmds' \
    '*:: :->args'

  case "$state" in
    cmds)
      _qlib_comp_values commands 'qfile command' \
        'each:Batch command execution with placeholders' \
        'rename:Collision-safe & cycle-safe batch rename' \
        'convert:Media converter (ffmpeg / ImageMagick)' \
        'compress:Image, video & audio compression' \
        'resize:Aspect-preserving image & video resizing' \
        'strip:Remove EXIF, GPS & container metadata'
      ;;
    args)
      case "${line[1]}" in
        each)
          local -a _qfile_words=("${words[@]}")
          _arguments -S \
            '(- *)'{-h,--help}'[Show usage and placeholders]' \
            '(-d --dry-run)'{-d,--dry-run}'[Preview commands without running]' \
            '(-R --recursive)'{-R,--recursive}'[Search directories recursively]' \
            '(-a --all)'{-a,--all}'[Include hidden dotfiles]' \
            '(-x --fail-fast)'{-x,--fail-fast}'[Stop on first failed task]' \
            '(-t --tasks)'{-t+,--tasks=}'[Max concurrent tasks (default 1, 0/auto for max)]:tasks:(1 2 4 8 auto)' \
            '1:patterns (comma-separated):_qfile_each_patterns' \
            '*:::command:_qfile_each_command'
          ;;
        rename)
          local -a _qfile_words=("${words[@]}")
          _arguments -S \
            '(- *)'{-h,--help}'[Show usage]' \
            '(-d --dry-run)'{-d,--dry-run}'[Preview renames without modifying files]' \
            '(-R --recursive)'{-R,--recursive}'[Search directories recursively]' \
            '(-a --all)'{-a,--all}'[Include hidden dotfiles]' \
            '--undo[Reverse the most recent qfile rename]' \
            '1:patterns (comma-separated):_qfile_each_patterns' \
            '2:template:_qfile_rename_template'
          ;;
        convert)
          _arguments -C -A '-*' \
            '(- *)'{-h,--help}'[Show usage]' \
            '(-rm --rm)'{-rm,--rm}'[Delete input file upon successful conversion]' \
            '1:input file:->input' \
            '2:output file:->output' \
            '*:backend args:->backend'
          case "$state" in
            input)   _qfile_media_files "${_QFILE_IMAGE_EXTS[@]}" "${_QFILE_VIDEO_EXTS[@]}" "${_QFILE_AUDIO_EXTS[@]}" ;;
            output)  _qfile_convert_output "${line[1]}" ;;
            backend) _qfile_convert_backend "${line[1]}" "${line[2]}" ;;
          esac
          ;;
        compress)
          _arguments -C \
            '(- *)'{-h,--help}'[Show usage]' \
            '(-r --replace)'{-r,--replace}'[Overwrite the original file in place]' \
            '1:file:->file' \
            '2:quality:->quality'
          case "$state" in
            file)    _qfile_media_files "${_QFILE_IMAGE_EXTS[@]}" "${_QFILE_VIDEO_EXTS[@]}" "${_QFILE_AUDIO_EXTS[@]}" ;;
            quality) _qfile_compress_quality "${line[1]}" ;;
          esac
          ;;
        resize)
          _arguments -C \
            '(- *)'{-h,--help}'[Show usage]' \
            '(-r --replace)'{-r,--replace}'[Overwrite the original file in place]' \
            '1:file:->file' \
            '2:size:->size'
          case "$state" in
            file) _qfile_media_files "${_QFILE_IMAGE_EXTS[@]}" "${_QFILE_VIDEO_EXTS[@]}" ;;
            size) _qfile_resize_size ;;
          esac
          ;;
        strip)
          _arguments -C \
            '(- *)'{-h,--help}'[Show usage]' \
            '(-r --replace)'{-r,--replace}'[Overwrite the original file in place]' \
            '1:file:->file'
          [[ "$state" == "file" ]] && _qfile_media_files "${_QFILE_IMAGE_EXTS[@]}" "${_QFILE_VIDEO_EXTS[@]}" "${_QFILE_AUDIO_EXTS[@]}"
          ;;
      esac
      ;;
  esac
}
if (( $+functions[compdef] )); then compdef _qfile qfile; fi
