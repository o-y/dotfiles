# ==============================================================================
# Configuration
# ==============================================================================

: ${ZSH_COMPILER_ISOLATE_MODULES:=1}
: ${ZSH_COMPILER_QUARANTINE:=0}
: ${ZSH_COMPILER_QUARANTINE_FLAG:="$HOME/.quarantine_broken_zsh_modules"}
: ${ZSH_COMPILER_ERROR_LOG:="$HOME/.zsh_loader_error.log"}
: ${ZSH_COMPILER_LAST_ERROR_LOG:="$HOME/.zsh_loader_last_error.log"}
: ${ZSH_COMPILER_QUARANTINE_LOG:="$HOME/.zsh_loader_quarantine.log"}
: ${ZSH_COMPILER_QUARANTINE_ACTIVE:="$HOME/.zsh_loader_quarantined.list"}


# ==============================================================================
# Logging & Diagnostics
# ==============================================================================

_compiler_timestamp() {
  zmodload -F zsh/datetime b:strftime p:EPOCHSECONDS 2>/dev/null
  if (( $+builtins[strftime] )); then
    strftime -s REPLY '%Y-%m-%dT%H:%M:%S%z' "$EPOCHSECONDS"
  else
    REPLY="$(date '+%Y-%m-%dT%H:%M:%S%z')"
  fi
}

_compiler_log_error() {
  local msg="$1"
  print -u2 -r -- "$msg"
  [[ -n "$ZSH_COMPILER_ERROR_LOG" ]]      && print -r -- "$msg" >> "$ZSH_COMPILER_ERROR_LOG"
  [[ -n "$ZSH_COMPILER_LAST_ERROR_LOG" ]] && print -r -- "$msg" >> "$ZSH_COMPILER_LAST_ERROR_LOG"
}

# Prints a numbered 3-line source excerpt highlighting $err_line.
_compiler_format_snippet() {
  local file="$1" err_line="$2"
  [[ -r "$file" && "$err_line" == <-> && "$err_line" -gt 0 ]] || return 0

  local -a lines=("${(@f)$(<"$file")}")
  local start=$(( err_line > 2 ? err_line - 1 : 1 ))
  local end=$(( err_line + 1 <= ${#lines} ? err_line + 1 : ${#lines} ))
  local i marker

  for (( i = start; i <= end; i++ )); do
    (( i == err_line )) && marker=">" || marker=" "
    printf "    %s %4d | %s\n" "$marker" "$i" "${lines[$i]}"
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
_compiler_parse_zsh_error() {
  local raw="$1" first_line="${1%%$'\n'*}"
  local err_line="" err_msg="$first_line"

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
  local cur_file="" cur_start=0 line_no=0 line

  while IFS= read -r line; do
    (( ++line_no ))
    if [[ "$line" == "### >>> "* ]]; then
      cur_file="${line#\#\#\# >>> }"
      cur_start=$(( line_no + 1 ))
    elif [[ "$line" == "### <<< "* ]]; then
      cur_file=""
    fi
    (( line_no >= target_line )) && break
  done < "$bundle"

  if [[ -n "$cur_file" ]]; then
    # Account for the 2-line isolation wrapper ("() {" and "0=...") when present
    local offset=$(( target_line - cur_start ))
    (( offset < 1 )) && offset=1
    reply=("$cur_file" "$offset")
    return 0
  fi
  reply=("$bundle" "$target_line")
  return 1
}

# Validates every file in $files individually with `zsh -fn` and populates
# $reply with the failing file paths while reporting exact errors.
_compiler_diagnose_files() {
  local -a files=("$@")
  local -a bad_files=()
  local file err_out
  local -a parsed=()

  for file in "${files[@]}"; do
    [[ -r "$file" ]] || continue
    if ! err_out="$(zsh -fn "$file" 2>&1)"; then
      _compiler_parse_zsh_error "$err_out"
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

# Returns success if the file is encrypted via git-crypt (pure Zsh).
_compiler_is_encrypted() {
  [[ -r "$1" ]] || return 1
  local header=""
  IFS= read -r -u 0 -k 10 header < "$1" 2>/dev/null
  [[ "$header" == *GITCRYPT* ]]
}

# Returns success if the file contains NUL bytes (binary content).
_compiler_is_binary() {
  [[ -r "$1" ]] || return 1
  local sample=""
  IFS= read -r -u 0 -k 512 sample < "$1" 2>/dev/null
  [[ "$sample" == *$'\0'* ]]
}

# Returns success if the file is a standalone executable script (#! shebang).
_compiler_is_script() {
  [[ -r "$1" ]] || return 1
  local header=""
  IFS= read -r -u 0 -k 2 header < "$1" 2>/dev/null
  [[ "$header" == "#!" ]]
}

_compiler_should_skip_platform() {
  case "$1" in
    *.darwin.zsh) [[ "$OSTYPE" != darwin* ]] && return 0 ;;
    *.linux.zsh)  [[ "$OSTYPE" != linux* ]]  && return 0 ;;
  esac
  return 1
}

_compiler_should_skip_path() {
  case "$1" in
    */.pixi/*|*/.build/*|*/.git/*|*/.pytest_cache/*|*/node_modules/*) return 0 ;;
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

  if _compiler_is_encrypted "$file" || _compiler_is_binary "$file" || _compiler_is_script "$file"; then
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
#   - isolates top-level `return`, `local`, `$0`, and `local_options` in `() { ... }`
#     unless `.noisolate.` or ZSH_COMPILER_ISOLATE_MODULES=0 is set
#   - adds boundary markers for exact line-number diagnostics
_compiler_emit_file() {
  local file="$1"
  [[ -r "$file" ]] || return 0

  local body
  body="$(<"$file")"

  # Strip UTF-8 BOM and normalize CRLF / stray CR
  local bom=$'\xef\xbb\xbf' cr=$'\r' lf=$'\n'
  body="${body#$bom}"
  body="${body//$cr$lf/$lf}"
  body="${body//$cr/$lf}"

  # Skip whitespace-only files
  [[ -n "${body//[[:space:]]/}" ]] || return 0

  print -r -- "### >>> $file"
  if _compiler_should_isolate "$file"; then
    print -r -- "() {"
    print -r -- "0=${(q)file}"
    print -r -- "$body"
    print -r -- "}"
  else
    print -r -- "$body"
  fi
  print -r -- "### <<< $file"
  print ""
}


# ==============================================================================
# Bundle Assembly, Validation & Atomic Commit
# ==============================================================================

_compiler_emit_sync_bundle() {
  local dest="$1" stamp="$2" output_defer="$3" has_defer="$4"
  shift 4
  local -a files=("$@")
  local f

  {
    print -r -- "### Generated at: $stamp"
    _compiler_emit_file "${MODULES_DIR:h}/hooks.zsh"

    print -r -- "zsh_pre_init"
    print ""

    for f in "${files[@]}"; do
      _compiler_emit_file "$f"
    done

    print -r -- "zsh_post_init"
    print ""

    if (( has_defer )); then
      print -r -- "_zsh_defer_stage_modules() {"
      print -r -- "  source ${(q)output_defer}"
      print -r -- "}"
    fi

    print -r -- "(( \$+functions[_schedule_plugins] )) && _schedule_plugins"
    print -r -- "if (( \$+functions[zsh-defer] )); then"
    (( has_defer )) && print -r -- "  zsh-defer -dmpr _zsh_defer_stage_modules"
    print -r -- "  zsh-defer -t 0.05 -dmpr _zsh_defer_stage_idle"
    print -r -- "else"
    (( has_defer )) && print -r -- "  _zsh_defer_stage_modules"
    print -r -- "  _zsh_defer_stage_idle"
    print -r -- "fi"
  } >| "$dest"
}

_compiler_emit_defer_bundle() {
  local dest="$1" stamp="$2"
  shift 2
  local -a files=("$@")
  local f

  {
    print -r -- "### Deferred modules generated at: $stamp"
    for f in "${files[@]}"; do
      _compiler_emit_file "$f"
    done
  } >| "$dest"
}

# Validates a temporary bundle with `zcompile -UR`. On failure, runs per-file
# and line-mapped diagnostics and populates $reply with offending file paths.
_compiler_validate_bundle() {
  local bundle="$1"
  shift
  local -a source_files=("$@")
  local err_out

  if err_out="$(zcompile -UR "$bundle" 2>&1)"; then
    rm -f "${bundle}.zwc"
    reply=()
    return 0
  fi

  rm -f "${bundle}.zwc"

  local REPLY=""
  _compiler_timestamp
  [[ -n "$ZSH_COMPILER_LAST_ERROR_LOG" ]] && : >| "$ZSH_COMPILER_LAST_ERROR_LOG"
  _compiler_log_error "=== [compiler] Build failed at $REPLY ==="

  # First pinpoint every individually broken module
  _compiler_diagnose_files "${source_files[@]}"
  local -a bad_files=("${reply[@]}")

  # Fallback: map bundle-level error line back to exact source file and line
  if (( ${#bad_files} == 0 )); then
    _compiler_parse_zsh_error "$err_out"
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
    print -r -- "[$stamp] QUARANTINED: $f" >> "$ZSH_COMPILER_QUARANTINE_LOG"
    print -u2 -r -- "[compiler] Quarantined broken module: $f"
  done
}

# Atomically swaps validated temp bundles into place and compiles them against
# their final paths. Restores previous known-good files if final zcompile fails.
_compiler_commit_bundles() {
  local tmp_sync="$1" out_sync="$2" tmp_defer="$3" out_defer="$4" has_defer="$5"
  local bak_sync="${out_sync}.prev.$$"
  local bak_sync_zwc="${out_sync}.zwc.prev.$$"
  local bak_defer="${out_defer}.prev.$$"
  local bak_defer_zwc="${out_defer}.zwc.prev.$$"

  _compiler_rollback() {
    [[ -f "$bak_sync" ]]      && mv -f "$bak_sync" "$out_sync"
    [[ -f "$bak_sync_zwc" ]]  && mv -f "$bak_sync_zwc" "${out_sync}.zwc"
    [[ -f "$bak_defer" ]]     && mv -f "$bak_defer" "$out_defer"
    [[ -f "$bak_defer_zwc" ]] && mv -f "$bak_defer_zwc" "${out_defer}.zwc"
    rm -f "$bak_sync" "$bak_sync_zwc" "$bak_defer" "$bak_defer_zwc"
  }

  # Snapshot existing known-good files before mutating anything
  [[ -f "$out_sync" ]]          && cp -p "$out_sync" "$bak_sync" 2>/dev/null
  [[ -f "${out_sync}.zwc" ]]    && cp -p "${out_sync}.zwc" "$bak_sync_zwc" 2>/dev/null
  [[ -f "$out_defer" ]]         && cp -p "$out_defer" "$bak_defer" 2>/dev/null
  [[ -f "${out_defer}.zwc" ]]   && cp -p "${out_defer}.zwc" "$bak_defer_zwc" 2>/dev/null

  if (( has_defer )); then
    if ! mv -f "$tmp_defer" "$out_defer" || ! zcompile -UR "$out_defer" 2>/dev/null; then
      _compiler_log_error "[compiler] Commit failed for $out_defer; rolling back to previous cache."
      _compiler_rollback
      return 1
    fi
  fi

  if ! mv -f "$tmp_sync" "$out_sync" || ! zcompile -UR "$out_sync" 2>/dev/null; then
    _compiler_log_error "[compiler] Commit failed for $out_sync; rolling back to previous cache."
    _compiler_rollback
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

# Pre-compiles plugin scripts in directories whose git repo ignores *.zwc.
_compiler_zcompile_plugins() {
  local plugins_dir="$1"
  [[ -d "$plugins_dir" ]] && (( $+commands[git] )) || return 0

  local plugin_dir f
  for plugin_dir in "$plugins_dir"/*(N/); do
    git -C "$plugin_dir" check-ignore -q "${plugin_dir}/.probe.zwc" 2>/dev/null || continue
    for f in \
      "$plugin_dir"/*.zsh~*.zwc(N.) \
      "$plugin_dir"/Functions/{Init,Util}/*~*.zwc(N.)
    do
      _compiler_zcompile_if_stale "$f"
    done
  done
}


# ==============================================================================
# Entrypoint
# ==============================================================================

# Usage: generate_static_loader [--quarantine]
generate_static_loader() {
  setopt local_options extended_glob

  local quarantine=$ZSH_COMPILER_QUARANTINE
  [[ -f "$ZSH_COMPILER_QUARANTINE_FLAG" ]] && quarantine=1
  while (( $# )) && [[ "$1" == --* ]]; do
    case "$1" in
      --quarantine)             quarantine=1; shift ;;
      --no-quarantine|--strict) quarantine=0; shift ;;
      *)                        shift ;;
    esac
  done

  local output_sync="$STATIC_LOADER"
  local output_defer="${STATIC_LOADER_DEFER:-${STATIC_LOADER%.zsh}_defer.zsh}"
  local tmp_sync="${output_sync}.tmp.$$"
  local tmp_defer="${output_defer}.tmp.$$"
  local -a sync_files=() sync_post_files=() defer_files=() defer_post_files=() skipped_files=()
  local -a quarantined=() reply=()
  local file f

  {
    for file in "$MODULES_DIR"/dependencies/**/*.zsh(N); do
      _compiler_process_file "$file" "sync"
    done
    for file in "$MODULES_DIR"/{public,private,goog}/**/*.zsh(N); do
      _compiler_process_file "$file" "defer"
    done

    local REPLY=""
    _compiler_timestamp
    local stamp="$REPLY"

    local -a all_sync=("${sync_files[@]}" "${sync_post_files[@]}")
    local -a all_defer=("${defer_files[@]}" "${defer_post_files[@]}")
    local has_defer=$(( ${#all_defer} > 0 ))

    # --- Build & validate synchronous bundle ---
    _compiler_emit_sync_bundle "$tmp_sync" "$stamp" "$output_defer" "$has_defer" "${all_sync[@]}"
    if ! _compiler_validate_bundle "$tmp_sync" "${MODULES_DIR:h}/hooks.zsh" "${all_sync[@]}"; then
      local -a bad_sync=("${reply[@]}")
      if (( ! quarantine || ${#bad_sync} == 0 )); then
        _compiler_log_error "[compiler] Aborting rebuild; previous loader preserved."
        return 1
      fi
      # Never quarantine hooks.zsh or core dependencies silently if hooks itself broke
      if (( ${bad_sync[(Ie)${MODULES_DIR:h}/hooks.zsh]} )); then
        _compiler_log_error "[compiler] Core hooks.zsh failed validation; cannot quarantine."
        return 1
      fi
      quarantined+=("${bad_sync[@]}")
      for f in "${bad_sync[@]}"; do
        all_sync=("${(@)all_sync:#$f}")
      done
      _compiler_emit_sync_bundle "$tmp_sync" "$stamp" "$output_defer" "$has_defer" "${all_sync[@]}"
      _compiler_validate_bundle "$tmp_sync" "${MODULES_DIR:h}/hooks.zsh" "${all_sync[@]}" || {
        _compiler_log_error "[compiler] Sync bundle still invalid after quarantine; previous loader preserved."
        return 1
      }
    fi

    # --- Build & validate deferred bundle ---
    if (( has_defer )); then
      _compiler_emit_defer_bundle "$tmp_defer" "$stamp" "${all_defer[@]}"
      if ! _compiler_validate_bundle "$tmp_defer" "${all_defer[@]}"; then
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
        _compiler_validate_bundle "$tmp_defer" "${all_defer[@]}" || {
          _compiler_log_error "[compiler] Deferred bundle still invalid after quarantine; previous loader preserved."
          return 1
        }
      fi
    fi

    # --- Commit both bundles atomically ---
    _compiler_commit_bundles "$tmp_sync" "$output_sync" "$tmp_defer" "$output_defer" "$has_defer" || return 1

    if (( ${#quarantined} > 0 )); then
      _compiler_record_quarantine "$stamp" "${quarantined[@]}"
      print -l -r -- "${quarantined[@]}" >| "$ZSH_COMPILER_QUARANTINE_ACTIVE"
    else
      rm -f "$ZSH_COMPILER_LAST_ERROR_LOG" "$ZSH_COMPILER_QUARANTINE_ACTIVE"
    fi

    # --- Pre-compile entrypoints and plugin scripts ---
    local custom_dir="${MODULES_DIR:h}"
    for f in "${custom_dir}/init.zsh" "$HOME/.zshrc" "$HOME/.zshenv" "$HOME/.zprofile"; do
      _compiler_zcompile_if_stale "$f"
    done
    _compiler_zcompile_plugins "${custom_dir}/static/zsh-custom/plugins"
  } always {
    rm -f "$tmp_sync" "${tmp_sync}.zwc" "$tmp_defer" "${tmp_defer}.zwc"
  }
}
