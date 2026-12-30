# ==============================================================================
# Configuration
# ==============================================================================

: "${DOTFILES_RUNTIME_DIR:=${XDG_RUNTIME_DIR:+${XDG_RUNTIME_DIR%/}/dotfiles}}"
: "${DOTFILES_RUNTIME_DIR:=/tmp/dotfiles-${UID}}"
[[ "$DOTFILES_RUNTIME_DIR" != "/" ]] && DOTFILES_RUNTIME_DIR="${DOTFILES_RUNTIME_DIR%/}"

: "${ZSH_COMPILER_ISOLATE_MODULES:=1}"
: "${ZSH_COMPILER_QUARANTINE:=0}"
: "${ZSH_COMPILER_QUARANTINE_FLAG:=$HOME/.quarantine_broken_zsh_modules}"
: "${ZSH_COMPILER_ERROR_LOG:=$HOME/.zsh_loader_error.log}"
: "${ZSH_COMPILER_LAST_ERROR_LOG:=$HOME/.zsh_loader_last_error.log}"
: "${ZSH_COMPILER_QUARANTINE_LOG:=$HOME/.zsh_loader_quarantine.log}"
: "${ZSH_COMPILER_QUARANTINE_ACTIVE:=$HOME/.zsh_loader_quarantined.list}"
: "${ZSH_COMPILER_LOCK_FILE:=${DOTFILES_RUNTIME_DIR}/rebuild.lock}"
: "${ZSH_COMPILER_PRUNE_GLOB:=(^(.pixi|.build|.git|.pytest_cache|node_modules|__pycache__)/)#}"

: "${ZSH_WATCHER_LOG:=$HOME/.zsh_loader_watcher.log}"
: "${ZSH_WATCHER_ACTIVE_POLL_CS:=15}"
: "${ZSH_WATCHER_IDLE_POLL_CS:=100}"
: "${ZSH_WATCHER_IDLE_AFTER_SEC:=60}"
: "${ZSH_WATCHER_DEBOUNCE_CS:=5}"
: "${ZSH_WATCHER_MAX_LOG_BYTES:=262144}"


# ==============================================================================
# Logging & Diagnostics
# ==============================================================================

_compiler_ensure_runtime_dir() {
  local dir="$1"
  [[ "$dir" != "/" ]] && dir="${dir%/}"
  [[ ! -L "$dir" && -d "$dir" && -O "$dir" ]] && return 0
  [[ -L "$dir" ]] && return 1
  mkdir -m 0700 -p "$dir" 2>/dev/null && [[ ! -L "$dir" && -d "$dir" && -O "$dir" ]]
}

_compiler_timestamp() {
  zmodload -F zsh/datetime b:strftime p:EPOCHSECONDS 2>/dev/null
  if (( $+builtins[strftime] )); then
    strftime -s REPLY '%Y-%m-%dT%H:%M:%S%z' "${EPOCHSECONDS:-0}"
  else
    REPLY="$(date '+%Y-%m-%dT%H:%M:%S%z')"
  fi
}

_compiler_log_error() {
  local msg="$1"
  print -u2 -r -- "$msg"
  [[ -n "$ZSH_COMPILER_ERROR_LOG" ]]      && print -r -- "$msg" >>! "$ZSH_COMPILER_ERROR_LOG"
  [[ -n "$ZSH_COMPILER_LAST_ERROR_LOG" ]] && print -r -- "$msg" >>! "$ZSH_COMPILER_LAST_ERROR_LOG"
}

# Prints a numbered 3-line source excerpt highlighting $err_line.
_compiler_format_snippet() {
  local file="$1" err_line="$2"
  [[ -r "$file" && "$err_line" == <-> && "$err_line" -gt 0 ]] || return 0

  local -a lines=("${(@f)$(<"$file")}")
  (( ${#lines} > 0 )) || return 0

  local clamped=$err_line
  (( clamped > ${#lines} )) && clamped=${#lines}
  local start=$(( clamped > 2 ? clamped - 1 : 1 ))
  local end=$(( clamped + 1 <= ${#lines} ? clamped + 1 : ${#lines} ))
  local i marker line_text

  for (( i = start; i <= end; i++ )); do
    (( i == err_line )) && marker=">" || marker=" "
    line_text="${lines[$i]%$'\r'}"
    printf "    %s %4d | %s\n" "$marker" "$i" "$line_text"
  done
}

# Renders a structured diagnostic block for a single file syntax error.
_compiler_report_file_error() {
  local file="$1" err_line="$2" err_msg="$3"
  local report=""
  report+="[compiler] Syntax error in: $file"
  [[ -n "$err_line" ]] && report+=":$err_line"
  report+=$'\n'"  Reason: ${err_msg:-zcompile failed}"

  local snippet="$(_compiler_format_snippet "$file" "$err_line")"
  [[ -n "$snippet" ]] && report+=$'\n'"$snippet"

  _compiler_log_error "$report"
}

# Parses zsh/zcompile error output ("path:line: message") into $reply=(line msg).
# Optional $2 specifies the known file path prefix to avoid misparsing paths containing ':digits:'.
_compiler_parse_zsh_error() {
  local raw="$1" known_prefix="${2:-}"
  local first_line="${raw%%$'\n'*}"
  local rest="$first_line"
  local err_line="" err_msg="$first_line"
  local -a match mbegin mend

  if [[ -n "$known_prefix" && "$rest" == "${known_prefix}:"* ]]; then
    rest="${rest#${known_prefix}:}"
    if [[ "$rest" =~ '^([0-9]+):[[:space:]]*(.*)$' ]]; then
      err_line="${match[1]}"
      err_msg="${match[2]}"
      reply=("$err_line" "$err_msg")
      return 0
    fi
  fi

  if [[ "$first_line" =~ ':([0-9]+):[[:space:]]*(.*)$' ]]; then
    err_line="${match[1]}"
    err_msg="${match[2]}"
  fi
  reply=("$err_line" "$err_msg")
}

# Maps a bundle line number back to the originating source file and local line.
# Populates $reply=(source_file relative_line).
_compiler_map_bundle_line() {
  local bundle="$1" target_line="$2"
  local cur_file="" marker_line=0 content_start=0 line_no=0 line

  while IFS= read -r line; do
    (( ++line_no ))
    if [[ "$line" == "### >>> "* ]]; then
      cur_file="${line#\#\#\# >>> }"
      marker_line=$line_no
      content_start=$(( line_no + 1 ))
    elif [[ -n "$cur_file" && "$line_no" -eq $(( marker_line + 1 )) && "$line" == "() {" ]]; then
      # Isolation wrapper adds 2 header lines: "() {" and "0=..."
      content_start=$(( marker_line + 3 ))
    elif [[ "$line" == "### <<< "* ]]; then
      cur_file=""
    fi
    (( line_no >= target_line )) && break
  done < "$bundle"

  if [[ -n "$cur_file" ]]; then
    local offset=$(( target_line - content_start + 1 ))
    (( offset < 1 )) && offset=1
    reply=("$cur_file" "$offset")
    return 0
  fi
  reply=("$bundle" "$target_line")
  return 1
}

# Reads $1 into $REPLY with UTF-8 BOM stripped and CRLF/CR normalized to LF.
_compiler_read_sanitized() {
  local file="$1"
  [[ -r "$file" ]] || { REPLY=""; return 1; }

  local body="$(<"$file")"
  local bom=$'\xef\xbb\xbf' cr=$'\r' lf=$'\n'
  [[ "$body" == "$bom"* ]] && body="${body#$bom}"
  if [[ "$body" == *$cr* ]]; then
    body="${body//$cr$lf/$lf}"
    body="${body//$cr/$lf}"
  fi
  REPLY="$body"
  return 0
}

# Validates every file in $files individually with `zsh -fn` on its sanitized
# content (matching emission), populating $reply with failing file paths.
_compiler_diagnose_files() {
  local -a files=("$@")
  local -a bad_files=()
  local file err_out REPLY=""
  local -a parsed=()

  for file in "${files[@]}"; do
    _compiler_read_sanitized "$file" || continue
    if ! err_out="$(zsh -fn /dev/stdin <<< "$REPLY" 2>&1)"; then
      _compiler_parse_zsh_error "$err_out" "/dev/stdin"
      parsed=("${reply[@]}")
      _compiler_report_file_error "$file" "${parsed[1]}" "${parsed[2]}"
      bad_files+=("$file")
    fi
  done

  reply=("${bad_files[@]}")
}


# ==============================================================================
# File Classification & Input Sanitization
# ==============================================================================

# Returns success if the file should be excluded based on its leading bytes:
# git-crypt ciphertext, binary (NUL bytes), or standalone executable (#! shebang).
# Reads at most 512 bytes once per file in pure Zsh.
_compiler_is_non_module_content() {
  local sample=""
  IFS= read -r -u 0 -k 512 sample < "$1" 2>/dev/null || [[ -n "$sample" ]] || return 0
  [[ "${sample[1,10]}" == *GITCRYPT* ]] && return 0
  [[ "$sample"         == *$'\0'*    ]] && return 0
  local bom=$'\xef\xbb\xbf'
  local clean="${sample#$bom}"
  [[ "${clean[1,2]}"   == "#!"       ]] && return 0
  return 1
}

_compiler_should_skip_platform() {
  case "${1:t}" in
    *.darwin.*) [[ "$OSTYPE" != darwin* ]] && return 0 ;;
    *.linux.*)  [[ "$OSTYPE" != linux* ]]  && return 0 ;;
  esac
  return 1
}

_compiler_should_skip_path() {
  case "$1" in
    */.pixi/*|*/.build/*|*/.git/*|*/.pytest_cache/*|*/node_modules/*|*/__pycache__/*) return 0 ;;
  esac
  return 1
}

_compiler_should_defer() {
  [[ "$2" == "sync" || "$1" == *.nodefer.* ]] && return 1
  return 0
}

_compiler_should_isolate() {
  (( ZSH_COMPILER_ISOLATE_MODULES )) || return 1
  [[ "$1" == *.noisolate.* ]] && return 1
  return 0
}

_compiler_process_file() {
  local file="$1" mode="$2"

  _compiler_should_skip_path "$file" && return

  # Skip broken symlinks, directories, unreadable, or empty files cleanly
  if [[ ! -f "$file" || ! -r "$file" ]]; then
    skipped_files+=("$file")
    return
  fi
  [[ -s "$file" ]] || return

  if _compiler_is_non_module_content "$file"; then
    skipped_files+=("$file")
    return
  fi

  _compiler_should_skip_platform "$file" && return

  local is_post=0
  [[ "$file" == *.post.* ]] && is_post=1

  if _compiler_should_defer "$file" "$mode"; then
    (( is_post )) && defer_post_files+=("$file") || defer_files+=("$file")
  else
    (( is_post )) && sync_post_files+=("$file") || sync_files+=("$file")
  fi
}


# ==============================================================================
# Module Emission
# ==============================================================================

# Emits a module verbatim at column 0 with input sanitization:
#   - strips UTF-8 BOM and normalizes CRLF -> LF
#   - guarantees a trailing newline (safe for heredocs, comments, continuations)
#   - isolates top-level `return`, `local`, and `$0` in `() { ... }` unless
#     `.noisolate.` or ZSH_COMPILER_ISOLATE_MODULES=0 (or forced via $2=1)
#   - adds boundary markers for exact line-number diagnostics
_compiler_emit_file() {
  local file="$1" force_isolate="${2:-0}"
  local REPLY=""
  _compiler_read_sanitized "$file" || return 0

  # Skip whitespace-only files (short-circuits on first non-whitespace char)
  [[ "$REPLY" == *[^[:space:]]* ]] || return 0

  print -r -- "### >>> $file"
  if (( force_isolate )) || _compiler_should_isolate "$file"; then
    print -r -- "() {"
    print -r -- "0=${(q)file}"
    print -r -- "$REPLY"
    print -r -- "}"
  else
    print -r -- "$REPLY"
  fi
  print -r -- "### <<< $file"
  print ""
}


# ==============================================================================
# Bundle Assembly, Validation & Atomic Commit
# ==============================================================================

_compiler_emit_sync_bundle() {
  local dest="$1" stamp="$2" output_defer="$3"
  shift 3
  local -a dep_files=() nodefer_files=()
  local f
  for f in "$@"; do
    if [[ "$f" == "$MODULES_DIR"/dependencies/* ]]; then
      dep_files+=("$f")
    else
      nodefer_files+=("$f")
    fi
  done

  {
    print -r -- "### Generated at: $stamp"

    # Stub compdef early so any sync module can queue completions before compinit
    print -r -- "typeset -ga _comp_def_queue=()"
    print -r -- "compdef() { _comp_def_queue+=(\"\${(j: :)\${(q)@}}\"); }"
    print -r -- ""

    for f in "${nodefer_files[@]}"; do
      _compiler_emit_file "$f"
    done

    print -r -- "_zsh_defer_stage_modules() {"
    print -r -- "  source ${(q)output_defer}"
    print -r -- "}"
    print -r -- ""

    # Hand off deferred bootstrap to ZLE turn 0 (immediately after prompt 1 renders)
    # so hooks, dependencies, history I/O, and defer queuing never delay prompt 1
    # and non-ZLE shells (`zsh -i -c ...`) never load zsh/zle or zsh/parameter.
    print -r -- "_zsh_defer_kickoff() {"
    print -r -- "  if (( \$# )) && [[ -n \"\${1-}\" ]]; then"
    print -r -- "    zle -F \$1 2>/dev/null"
    print -r -- "    exec {1}>&-"
    print -r -- "  fi"
    print -r -- "  if [[ -z \"\${HISTFILE-}\" ]]; then"
    print -r -- "    HISTFILE=\"\$HOME/.zsh_history\""
    print -r -- "    [[ -r \"\$HISTFILE\" ]] && fc -R \"\$HISTFILE\""
    print -r -- "  fi"
    _compiler_emit_file "${MODULES_DIR:h}/hooks.zsh" 1
    print -r -- "zsh_pre_init"
    print -r -- ""
    for f in "${dep_files[@]}"; do
      _compiler_emit_file "$f" 1
    done
    print -r -- "zsh_post_init"
    print -r -- ""
    print -r -- "(( \${+functions[_schedule_plugins]} )) && _schedule_plugins"
    print -r -- "if [[ -o zle && -t 0 ]] && (( \${+functions[zsh-defer]} )); then"
    print -r -- "  zsh-defer -dmpr _zsh_defer_stage_modules"
    print -r -- "  zsh-defer -dmpr _zsh_defer_stage_idle"
    print -r -- "else"
    print -r -- "  _zsh_defer_stage_modules"
    print -r -- "  _zsh_defer_stage_idle"
    print -r -- "fi"
    print -r -- "unfunction _zsh_defer_kickoff 2>/dev/null"
    print -r -- "}"
    print -r -- ""
    print -r -- "_zsh_bootstrap_defer() {"
    print -r -- "  precmd_functions=(\"\${(@)precmd_functions[@]:#_zsh_bootstrap_defer}\")"
    print -r -- "  if [[ -o zle && -t 0 ]]; then"
    print -r -- "    local fd"
    print -r -- "    exec {fd}</dev/null"
    print -r -- "    if ! zle -F \$fd _zsh_defer_kickoff 2>/dev/null; then"
    print -r -- "      exec {fd}>&-"
    print -r -- "      _zsh_defer_kickoff"
    print -r -- "    fi"
    print -r -- "  else"
    print -r -- "    _zsh_defer_kickoff"
    print -r -- "  fi"
    print -r -- "  unfunction _zsh_bootstrap_defer 2>/dev/null"
    print -r -- "}"
    print -r -- "typeset -gaU precmd_functions"
    print -r -- "precmd_functions+=(_zsh_bootstrap_defer)"
  } >| "$dest"
}

_compiler_emit_defer_bundle() {
  local dest="$1" stamp="$2"
  shift 2
  local -a files=("$@")
  local f

  {
    print -r -- "### Deferred modules generated at: $stamp"
    if (( ${#files} == 0 )); then
      print -r -- ":"
    else
      for f in "${files[@]}"; do
        _compiler_emit_file "$f"
      done
    fi
  } >| "$dest"
}

# Validates a temporary bundle with `zsh -fn` (fast parse-only check without
# writing throwaway .zwc bytecode). On failure, runs per-file and line-mapped
# diagnostics and populates $reply with offending file paths.
_compiler_validate_bundle() {
  local bundle="$1"
  shift
  local -a source_files=("$@")
  local err_out

  if err_out="$(zsh -fn "$bundle" 2>&1)"; then
    reply=()
    return 0
  fi

  local REPLY=""
  _compiler_timestamp
  if (( ! _err_log_reset )); then
    [[ -n "$ZSH_COMPILER_LAST_ERROR_LOG" ]] && : >| "$ZSH_COMPILER_LAST_ERROR_LOG"
    _err_log_reset=1
  fi
  _compiler_log_error "=== [compiler] Build failed at $REPLY ==="

  # First pinpoint every individually broken module
  _compiler_diagnose_files "${source_files[@]}"
  local -a bad_files=("${reply[@]}")

  # Fallback: map bundle-level error line back to exact source file and line
  if (( ${#bad_files} == 0 )); then
    _compiler_parse_zsh_error "$err_out" "$bundle"
    local err_line="${reply[1]}" err_msg="${reply[2]}"
    if [[ -n "$err_line" ]]; then
      _compiler_map_bundle_line "$bundle" "$err_line"
      local mapped_file="${reply[1]}" mapped_line="${reply[2]}"
      _compiler_report_file_error "$mapped_file" "$mapped_line" "$err_msg"
      [[ "$mapped_file" != "$bundle" ]] && bad_files+=("$mapped_file")
    else
      _compiler_log_error "[compiler] Bundle compilation error: $err_out"
    fi
  fi

  reply=("${bad_files[@]}")
  return 1
}

# Records quarantined files to the quarantine log and warns the user.
_compiler_record_quarantine() {
  local stamp="$1"
  shift
  local f
  for f in "$@"; do
    print -r -- "[$stamp] QUARANTINED: $f" >>! "$ZSH_COMPILER_QUARANTINE_LOG"
    print -u2 -r -- "[compiler] Quarantined broken module: $f"
  done
}

# Restores each target from its backup if one existed, otherwise removes any
# newly written target so failed commits never leave partial/orphaned files.
_compiler_rollback_pair() {
  local target="$1" bak="$2"
  if [[ -f "$bak" ]]; then
    mv -f "$bak" "$target"
  else
    rm -f "$target"
  fi
}

# Atomically swaps validated temp bundles into place and compiles them against
# their final paths. Restores previous known-good files if final zcompile fails.
_compiler_commit_bundles() {
  local tmp_sync="$1" out_sync="$2" tmp_defer="$3" out_defer="$4" tag="$5"
  local bak_sync="${out_sync}.prev.${tag}"
  local bak_sync_zwc="${out_sync}.zwc.prev.${tag}"
  local bak_defer="${out_defer}.prev.${tag}"
  local bak_defer_zwc="${out_defer}.zwc.prev.${tag}"
  local zc_err=""

  # Snapshot existing known-good files before mutating anything; abort if any
  # backup fails (e.g. ENOSPC) so the working cache is never put at risk.
  local backup_ok=1
  if [[ -f "$out_sync" ]]        && ! cp -p "$out_sync"        "$bak_sync"      2>/dev/null; then backup_ok=0; fi
  if [[ -f "${out_sync}.zwc" ]]  && ! cp -p "${out_sync}.zwc"  "$bak_sync_zwc"  2>/dev/null; then backup_ok=0; fi
  if [[ -f "$out_defer" ]]       && ! cp -p "$out_defer"       "$bak_defer"     2>/dev/null; then backup_ok=0; fi
  if [[ -f "${out_defer}.zwc" ]] && ! cp -p "${out_defer}.zwc" "$bak_defer_zwc" 2>/dev/null; then backup_ok=0; fi

  if (( ! backup_ok )); then
    _compiler_log_error "[compiler] Backup failed before commit; previous cache preserved."
    rm -f "$bak_sync" "$bak_sync_zwc" "$bak_defer" "$bak_defer_zwc"
    return 1
  fi

  if ! mv -f "$tmp_defer" "$out_defer" || ! zc_err="$(zcompile -UR "$out_defer" 2>&1)"; then
    _compiler_log_error "[compiler] Commit failed for $out_defer${zc_err:+: $zc_err}; rolling back to previous cache."
    _compiler_rollback_pair "$out_sync"        "$bak_sync"
    _compiler_rollback_pair "${out_sync}.zwc"  "$bak_sync_zwc"
    _compiler_rollback_pair "$out_defer"       "$bak_defer"
    _compiler_rollback_pair "${out_defer}.zwc" "$bak_defer_zwc"
    return 1
  fi

  if ! mv -f "$tmp_sync" "$out_sync" || ! zc_err="$(zcompile -UR "$out_sync" 2>&1)"; then
    _compiler_log_error "[compiler] Commit failed for $out_sync${zc_err:+: $zc_err}; rolling back to previous cache."
    _compiler_rollback_pair "$out_sync"        "$bak_sync"
    _compiler_rollback_pair "${out_sync}.zwc"  "$bak_sync_zwc"
    _compiler_rollback_pair "$out_defer"       "$bak_defer"
    _compiler_rollback_pair "${out_defer}.zwc" "$bak_defer_zwc"
    return 1
  fi

  rm -f "$bak_sync" "$bak_sync_zwc" "$bak_defer" "$bak_defer_zwc"
  return 0
}


# ==============================================================================
# Standalone Bytecode Pre-Compilation
# ==============================================================================

# Compiles a standalone zsh file to .zwc if non-empty and missing or stale.
_compiler_zcompile_if_stale() {
  local f="$1"
  [[ -s "$f" && -r "$f" && -w "${f:h}" ]] || return 0
  if [[ ! -f "${f}.zwc" || "$f" -nt "${f}.zwc" ]]; then
    zcompile -UR "$f" 2>/dev/null
  fi
}

# Generates a compiled macOS system PATH cache from /etc/paths and /etc/paths.d/*
# for .zshenv login shells (matching macOS path_helper prepend precedence).
_compiler_cache_darwin_paths() {
  [[ "$OSTYPE" == darwin* ]] || return 0
  local target="$HOME/.zsh_darwin_paths.zsh"
  local compiler_file="${MODULES_DIR:h}/compiler.zsh"
  local tag="${1:-$$}"

  local stale=0 f
  if [[ ! -f "$target" || ! -f "${target}.zwc" ]]; then
    stale=1
  else
    for f in "$compiler_file" /etc/paths /etc/paths.d /etc/paths.d/*(N-.); do
      if [[ -e "$f" && "$f" -nt "$target" ]]; then
        stale=1
        break
      fi
    done
  fi
  (( stale )) || return 0

  local -a sys_paths=()
  for f in /etc/paths /etc/paths.d/*(N-.); do
    [[ -f "$f" && -r "$f" ]] && sys_paths+=(${(f)"$(<$f)"})
  done
  (( ${#sys_paths} )) || return 0

  local tmp="${target}.tmp.${tag}"
  {
    print -r -- "path=(${(j: :)${(@q)sys_paths}} \"\${path[@]}\")" >| "$tmp" &&
    mv -f "$tmp" "$target" &&
    zcompile -UR "$target" 2>/dev/null
  } always {
    rm -f "$tmp"
  }
}

# Pre-compiles plugin scripts in directories whose git repo ignores *.zwc.
_compiler_zcompile_plugins() {
  local plugins_dir="$1"
  [[ -d "$plugins_dir" ]] && (( $+commands[git] )) || return 0

  local -a candidates=(
    "$plugins_dir"/*/*.zsh~*.zwc(N-.)
    "$plugins_dir"/*/Functions/{Init,Util}/*~*.zwc(DN-.)
  )
  local -A checked_dirs=()
  local f dir

  for f in "${candidates[@]}"; do
    [[ -s "$f" && -r "$f" && -w "${f:h}" ]] || continue
    [[ -f "${f}.zwc" && ! "$f" -nt "${f}.zwc" ]] && continue

    # Determine top-level plugin directory under $plugins_dir
    dir="${f#$plugins_dir/}"
    dir="$plugins_dir/${dir%%/*}"
    if [[ -z "${checked_dirs[$dir]-}" ]]; then
      if git -C "$dir" check-ignore -q "${dir}/.probe.zwc" 2>/dev/null; then
        checked_dirs[$dir]=1
      else
        checked_dirs[$dir]=0
      fi
    fi
    (( checked_dirs[$dir] )) && zcompile -UR "$f" 2>/dev/null
  done
  return 0
}


# ==============================================================================
# Entrypoint
# ==============================================================================

# Usage: generate_static_loader [--quarantine|--strict]
generate_static_loader() {
  emulate -L zsh
  setopt extended_glob

  [[ -n "${STATIC_LOADER-}" && -n "${MODULES_DIR-}" ]] || {
    print -u2 -r -- "[compiler] STATIC_LOADER and MODULES_DIR must be set."
    return 1
  }

  local quarantine=$ZSH_COMPILER_QUARANTINE
  [[ -f "$ZSH_COMPILER_QUARANTINE_FLAG" ]] && quarantine=1
  while (( $# )) && [[ "$1" == --* ]]; do
    case "$1" in
      --quarantine)             quarantine=1; shift ;;
      --no-quarantine|--strict) quarantine=0; shift ;;
      *)                        shift ;;
    esac
  done

  zmodload -F zsh/system b:zsystem p:sysparams 2>/dev/null
  local tag="${sysparams[pid]:-$$}.$RANDOM"

  local output_sync="$STATIC_LOADER"
  local output_defer="${STATIC_LOADER_DEFER:-${STATIC_LOADER%.zsh}_defer.zsh}"
  local tmp_sync="${output_sync}.tmp.${tag}"
  local tmp_defer="${output_defer}.tmp.${tag}"
  local -a sync_files=() sync_post_files=() defer_files=() defer_post_files=() skipped_files=()
  local -a quarantined=() reply=()
  local -i _err_log_reset=0
  local file f lock_fd=""

  # Serialize concurrent rebuilds across shells and watch_static_loader
  if [[ -n "$ZSH_COMPILER_LOCK_FILE" ]] && (( $+builtins[zsystem] )); then
    if _compiler_ensure_runtime_dir "${ZSH_COMPILER_LOCK_FILE:h}"; then
      : >>! "$ZSH_COMPILER_LOCK_FILE" 2>/dev/null
      zsystem flock -f lock_fd "$ZSH_COMPILER_LOCK_FILE" 2>/dev/null
    fi
  fi

  local prune="$ZSH_COMPILER_PRUNE_GLOB"

  {
    for file in "$MODULES_DIR"/dependencies/${~prune}*.zsh(N-.); do
      _compiler_process_file "$file" "sync"
    done
    for file in "$MODULES_DIR"/{public,private,goog}/${~prune}*.zsh(N-.); do
      _compiler_process_file "$file" "defer"
    done

    local REPLY=""
    _compiler_timestamp
    local stamp="$REPLY"

    local -a all_sync=("${sync_files[@]}" "${sync_post_files[@]}")
    local -a all_defer=("${defer_files[@]}" "${defer_post_files[@]}")

    # --- Build & validate synchronous bundle ---
    _compiler_emit_sync_bundle "$tmp_sync" "$stamp" "$output_defer" "${all_sync[@]}"
    if ! _compiler_validate_bundle "$tmp_sync" "${MODULES_DIR:h}/hooks.zsh" "${all_sync[@]}"; then
      local -a bad_sync=("${reply[@]}")
      if (( ! quarantine || ${#bad_sync} == 0 )); then
        _compiler_log_error "[compiler] Aborting rebuild; previous loader preserved."
        return 1
      fi
      # Never quarantine hooks.zsh silently if core hooks itself broke
      if (( ${bad_sync[(Ie)${MODULES_DIR:h}/hooks.zsh]} )); then
        _compiler_log_error "[compiler] Core hooks.zsh failed validation; cannot quarantine."
        return 1
      fi
      quarantined+=("${bad_sync[@]}")
      for f in "${bad_sync[@]}"; do
        all_sync=("${(@)all_sync:#$f}")
      done
      _compiler_emit_sync_bundle "$tmp_sync" "$stamp" "$output_defer" "${all_sync[@]}"
      _compiler_validate_bundle "$tmp_sync" "${MODULES_DIR:h}/hooks.zsh" "${all_sync[@]}" || {
        _compiler_log_error "[compiler] Sync bundle still invalid after quarantine; previous loader preserved."
        return 1
      }
    fi

    # --- Build & validate deferred bundle (always emitted to preserve two-file invariant) ---
    _compiler_emit_defer_bundle "$tmp_defer" "$stamp" "${all_defer[@]}"
    if (( ${#all_defer} > 0 )) && ! _compiler_validate_bundle "$tmp_defer" "${all_defer[@]}"; then
      local -a bad_defer=("${reply[@]}")
      if (( ! quarantine || ${#bad_defer} == 0 )); then
        _compiler_log_error "[compiler] Aborting rebuild; previous loader preserved."
        return 1
      fi
      quarantined+=("${bad_defer[@]}")
      for f in "${bad_defer[@]}"; do
        all_defer=("${(@)all_defer:#$f}")
      done
      _compiler_emit_defer_bundle "$tmp_defer" "$stamp" "${all_defer[@]}"
      if (( ${#all_defer} > 0 )); then
        _compiler_validate_bundle "$tmp_defer" "${all_defer[@]}" || {
          _compiler_log_error "[compiler] Deferred bundle still invalid after quarantine; previous loader preserved."
          return 1
        }
      fi
    fi

    # --- Commit both bundles atomically ---
    _compiler_commit_bundles "$tmp_sync" "$output_sync" "$tmp_defer" "$output_defer" "$tag" || return 1

    if (( ${#quarantined} > 0 )); then
      _compiler_record_quarantine "$stamp" "${quarantined[@]}"
      print -l -r -- "${quarantined[@]}" >| "$ZSH_COMPILER_QUARANTINE_ACTIVE"
    else
      rm -f "$ZSH_COMPILER_LAST_ERROR_LOG" "$ZSH_COMPILER_QUARANTINE_ACTIVE"
    fi

    # --- Pre-compile entrypoints, system path cache, and plugin scripts ---
    local custom_dir="${MODULES_DIR:h}"
    _compiler_cache_darwin_paths "$tag"
    for f in "${custom_dir}/init.zsh" "$HOME/.zshrc" "$HOME/.zshenv" "$HOME/.zprofile"; do
      _compiler_zcompile_if_stale "$f"
    done
    _compiler_zcompile_plugins "${custom_dir}/static/zsh-custom/plugins"
    return 0
  } always {
    rm -f "$tmp_sync" "${tmp_sync}.zwc" "$tmp_defer" "${tmp_defer}.zwc"
    [[ -n "$lock_fd" ]] && zsystem flock -u "$lock_fd" 2>/dev/null
  }
}


# ==============================================================================
# Pure-Zsh Background Cache Watcher
# ==============================================================================

# Device-agnostic background watcher using only Zsh standard modules
# (zsh/stat, zsh/zselect, zsh/system, zsh/files, zsh/datetime). Keeps the
# compiled loader fresh on source edits and maintains an O(1) ready sentinel
# for zero-overhead eager shell startup.
#
# Usage:
#   zsh -f -c 'source "$1/compiler.zsh" && watch_static_loader "$1"' dotfiles-watch <custom_dir>
watch_static_loader() {
  emulate -L zsh
  setopt extended_glob no_unset

  # Detach from inherited TTY/PTY file descriptors so closing a terminal or
  # SSH session never hangs waiting on the background watcher.
  exec </dev/null >/dev/null 2>&1
  local _fd
  for _fd in {3..64}; do
    [[ -t $_fd ]] && { exec {_fd}>&-; } 2>/dev/null
  done

  zmodload -F zsh/stat     b:zstat           || return 1
  zmodload -F zsh/zselect  b:zselect         || return 1
  zmodload -F zsh/system   b:zsystem         || return 1
  zmodload -F zsh/files    b:zf_rm           2>/dev/null
  zmodload -F zsh/datetime b:strftime p:EPOCHSECONDS p:EPOCHREALTIME 2>/dev/null

  local custom_dir="${${1:-$HOME/dotfiles/custom}:A}"
  local modules_dir="${custom_dir}/modules"
  local compiler_file="${custom_dir}/compiler.zsh"
  local prune="$ZSH_COMPILER_PRUNE_GLOB"

  local static_loader="${STATIC_LOADER:-$HOME/.zsh_static_loader.zsh}"
  local static_defer="${STATIC_LOADER_DEFER:-$HOME/.zsh_static_loader_defer.zsh}"

  local runtime_dir="$DOTFILES_RUNTIME_DIR"
  _compiler_ensure_runtime_dir "$runtime_dir" || return 1

  local lock_file="${runtime_dir}/watch.lock"
  local pid_file="${runtime_dir}/watch.pid"
  local ready_file="${runtime_dir}/watch.ready"
  local rebuild_lock="${ZSH_COMPILER_LOCK_FILE:-${runtime_dir}/rebuild.lock}"

  local log_file="$ZSH_WATCHER_LOG"
  local -i active_poll_cs="$ZSH_WATCHER_ACTIVE_POLL_CS"
  local -i idle_poll_cs="$ZSH_WATCHER_IDLE_POLL_CS"
  local -i idle_after_sec="$ZSH_WATCHER_IDLE_AFTER_SEC"
  local -i debounce_cs="$ZSH_WATCHER_DEBOUNCE_CS"
  local -i max_log_bytes="$ZSH_WATCHER_MAX_LOG_BYTES"
  local -i last_activity=$SECONDS

  local lock_fd=""
  local -a watched=()
  local fingerprint="" failed_fp=""

  _w_rm() {
    (( $+builtins[zf_rm] )) && zf_rm -f "$@" || rm -f "$@"
  }

  _w_trim_log() {
    local -a sz=()
    if [[ -f "$log_file" ]] && zstat -A sz +size "$log_file" 2>/dev/null \
       && (( ${sz[1]:-0} > max_log_bytes )); then
      local -a lines=("${(@f)$(<"$log_file")}")
      if (( ${#lines} > 200 )); then
        local -i start=$(( ${#lines} - 199 ))
        print -l -r -- "${(@)lines[$start,-1]}" >| "$log_file"
      else
        : >| "$log_file"
      fi
    fi
  }

  _w_log() {
    local ts=""
    if (( $+builtins[strftime] )); then
      strftime -s ts '%Y-%m-%d %H:%M:%S' "${EPOCHSECONDS:-0}"
    else
      ts="watcher"
    fi
    print -r -- "[$ts] [dotfiles-watch] $1" >>! "$log_file"
  }

  _w_cleanup() {
    _w_rm "$ready_file" "$pid_file"
    [[ -n "$lock_fd" ]] && zsystem flock -u "$lock_fd" 2>/dev/null
  }

  _w_collect_paths() {
    local -a candidates=(
      "${custom_dir}/hooks.zsh"
      "$compiler_file"
      "${custom_dir}/init.zsh"
      "$modules_dir"
      "$modules_dir"/(dependencies|public|private|goog)(N-/)
      "$modules_dir"/(dependencies|public|private|goog)/${~prune}^(.pixi|.build|.git|.pytest_cache|node_modules|__pycache__)(N-/)
      "$modules_dir"/(dependencies|public|private|goog)/${~prune}*.zsh(N-.)
    )
    if [[ "${OSTYPE-}" == darwin* ]]; then
      candidates+=(/etc/paths /etc/paths.d /etc/paths.d/*(N-.))
    fi

    watched=()
    local p
    for p in "${(u)candidates[@]}"; do
      [[ -e "$p" ]] && watched+=("$p")
    done
  }

  # Computes a NUL-delimited composite fingerprint (nanosecond mtime/ctime,
  # size, inode) across all watched paths into $REPLY so same-second in-place
  # edits, atomic renames, and filenames with spaces are tracked reliably.
  _w_fingerprint() {
    (( ${#watched} > 0 )) || { REPLY=""; return 0; }
    local -a m=() c=() s=() i=()
    zstat -F '%s.%N' -A m +mtime "${watched[@]}" 2>/dev/null || return 1
    zstat -F '%s.%N' -A c +ctime "${watched[@]}" 2>/dev/null || return 1
    zstat -A s +size  "${watched[@]}" 2>/dev/null || return 1
    zstat -A i +inode "${watched[@]}" 2>/dev/null || return 1
    REPLY="${(pj:\0:)watched}"$'\x1f'"${(pj:\0:)m}"$'\x1f'"${(pj:\0:)c}"$'\x1f'"${(pj:\0:)s}"$'\x1f'"${(pj:\0:)i}"
    return 0
  }

  _w_file_sig() {
    local f="$1"
    local -a m=() c=() s=() i=()
    zstat -F '%s.%N' -A m +mtime "$f" 2>/dev/null || return 1
    zstat -F '%s.%N' -A c +ctime "$f" 2>/dev/null || return 1
    zstat -A s +size  "$f" 2>/dev/null || return 1
    zstat -A i +inode "$f" 2>/dev/null || return 1
    REPLY="${m[1]:-}:${c[1]:-}:${s[1]:-}:${i[1]:-}"
    return 0
  }

  _w_is_stale() {
    [[ ! -f "$static_loader" || ! -f "$static_defer" ]] && return 0

    local f
    for f in "${watched[@]}"; do
      [[ "$f" -nt "$static_loader" ]] && return 0
    done

    if [[ "${OSTYPE-}" == darwin* && -f "$HOME/.zsh_darwin_paths.zsh" ]]; then
      for f in "$compiler_file" /etc/paths /etc/paths.d /etc/paths.d/*(N-.); do
        if [[ -e "$f" && "$f" -nt "$HOME/.zsh_darwin_paths.zsh" ]]; then
          return 0
        fi
      done
    fi
    return 1
  }

  _w_run_rebuild() {
    _w_trim_log
    local t0="${EPOCHREALTIME:-0}"
    local rc=0

    (
      MODULES_DIR="$modules_dir"
      STATIC_LOADER="$static_loader"
      STATIC_LOADER_DEFER="$static_defer"
      DOTFILES_RUNTIME_DIR="$runtime_dir"
      ZSH_COMPILER_LOCK_FILE="$rebuild_lock"
      source "$compiler_file" &&
      generate_static_loader
    ) >>! "$log_file" 2>&1 || rc=$?

    local t1="${EPOCHREALTIME:-0}"
    local elapsed_ms=""
    if [[ "$t0" != "0" && "$t1" != "0" ]]; then
      printf -v elapsed_ms '%.1f' $(( (t1 - t0) * 1000.0 ))
    fi

    if (( rc == 0 )); then
      _w_log "cache rebuilt (${elapsed_ms:-?} ms)"
    else
      _w_log "rebuild FAILED (exit $rc, ${elapsed_ms:-?} ms); previous cache preserved"
    fi
    return $rc
  }

  _w_maybe_self_reload() {
    local curr_sig="" REPLY=""
    _w_file_sig "$compiler_file" || return 0
    curr_sig="$REPLY"
    [[ "$curr_sig" == "$self_sig" ]] && return 0

    if zsh -f -c 'source "$1" && (( $+functions[watch_static_loader] ))' _ "$compiler_file" 2>>"$log_file"; then
      _w_log "compiler.zsh updated; reloading watcher"
      # Keep $pid_file intact across exec (PID is preserved); clear ready & release lock.
      # Force one rebuild after exec so older-mtime reverts of compiler.zsh still recompile.
      _w_rm "$ready_file"
      [[ -n "$lock_fd" ]] && zsystem flock -u "$lock_fd" 2>/dev/null
      DOTFILES_RUNTIME_DIR="$runtime_dir" ZSH_WATCHER_FORCE_REBUILD=1 \
        exec zsh -f -c 'source "$1/compiler.zsh" && watch_static_loader "$1"' dotfiles-watch "$custom_dir"
    else
      _w_log "compiler.zsh validation failed; keeping current watcher alive"
      self_sig="$curr_sig"
    fi
  }

  _w_sync_until_quiescent() {
    local before_fp="" after_fp="" REPLY=""
    local -i attempt=0 quiescent=0 build_rc=0

    while (( ++attempt <= 5 )); do
      _w_rm "$ready_file"
      _w_collect_paths
      _w_fingerprint && before_fp="$REPLY" || before_fp=""

      build_rc=0
      _w_run_rebuild || build_rc=$?

      _w_collect_paths
      if ! _w_fingerprint; then
        zselect -t "$debounce_cs"
        continue
      fi
      after_fp="$REPLY"

      if [[ -n "$before_fp" && "$after_fp" == "$before_fp" ]]; then
        fingerprint="$after_fp"
        quiescent=1
        break
      fi

      zselect -t "$debounce_cs"
    done

    last_activity=$SECONDS
    if (( quiescent && build_rc == 0 )); then
      failed_fp=""
      print -r -- "$$" >| "$ready_file"
    elif (( quiescent && build_rc != 0 )); then
      failed_fp="$fingerprint"
      # Keep ready sentinel only if a previous known-good cache is intact so
      # eager shells don't re-run the failing build on every launch; if loader
      # files are missing, leave ready unset and avoid spinning via failed_fp.
      [[ -f "$static_loader" && -f "$static_defer" ]] && print -r -- "$$" >| "$ready_file"
    fi
  }

  trap '' HUP PIPE

  : >>! "$lock_file" 2>/dev/null || return 1
  if ! zsystem flock -t 0 -f lock_fd "$lock_file" 2>/dev/null; then
    return 0
  fi

  # Install cleanup traps only after single-instance flock succeeds so duplicate
  # startups never remove the active watcher's PID or ready files.
  TRAPTERM() { _w_log "received SIGTERM; shutting down"; _w_cleanup; exit 0; }
  TRAPINT()  { _w_log "received SIGINT; shutting down";  _w_cleanup; exit 0; }

  _w_rm "$ready_file"
  print -r -- "$$" >| "$pid_file"
  _w_trim_log
  _w_log "watching $custom_dir (pid $$, poll $(( active_poll_cs * 10 ))ms/$(( idle_poll_cs * 10 ))ms)"

  local self_sig="" REPLY=""
  local -i poll_cs="$active_poll_cs"
  local -i force_initial="${ZSH_WATCHER_FORCE_REBUILD:-0}"
  unset ZSH_WATCHER_FORCE_REBUILD
  _w_file_sig "$compiler_file" && self_sig="$REPLY"

  # Capture initial fingerprint before staleness check to eliminate startup TOCTOU
  _w_collect_paths
  _w_fingerprint && fingerprint="$REPLY"
  if (( force_initial )) || _w_is_stale; then
    _w_sync_until_quiescent
    _w_maybe_self_reload
  elif [[ -n "$fingerprint" ]]; then
    print -r -- "$$" >| "$ready_file"
  fi

  while true; do
    if (( SECONDS - last_activity >= idle_after_sec )); then
      poll_cs=$idle_poll_cs
    else
      poll_cs=$active_poll_cs
    fi
    zselect -t "$poll_cs"

    local loader_missing=0 sources_changed=0
    [[ ! -f "$static_loader" || ! -f "$static_defer" ]] && loader_missing=1
    if ! _w_fingerprint || [[ "$REPLY" != "$fingerprint" ]]; then
      sources_changed=1
    fi

    # Do not spin rebuilding if loader is missing due to an unchanged syntax error
    if (( loader_missing && ! sources_changed )) && [[ -n "$failed_fp" && "$fingerprint" == "$failed_fp" ]]; then
      continue
    fi

    if (( loader_missing || sources_changed )); then
      _w_rm "$ready_file"
      last_activity=$SECONDS
      zselect -t "$debounce_cs"

      # If only the loader files disappeared (e.g. `dotfiles compiler clean`),
      # wait for any in-flight rebuild before deciding whether to rebuild again.
      if (( loader_missing && ! sources_changed )) && [[ -f "$rebuild_lock" ]]; then
        local rfd=""
        if zsystem flock -f rfd "$rebuild_lock" 2>/dev/null; then
          zsystem flock -u "$rfd" 2>/dev/null
        fi
        if ! _w_is_stale && _w_fingerprint && [[ "$REPLY" == "$fingerprint" ]]; then
          failed_fp=""
          print -r -- "$$" >| "$ready_file"
          continue
        fi
      fi

      _w_maybe_self_reload
      _w_sync_until_quiescent
      _w_maybe_self_reload
    fi
  done
}
