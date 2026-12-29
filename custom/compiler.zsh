# --- Helpers ---

# Returns success if the file is encrypted via git-crypt (pure Zsh, zero forks)
_compiler_is_encrypted() {
  [[ -r "$1" ]] || return 1
  local header=""
  IFS= read -r -u 0 -k 10 header < "$1" 2>/dev/null
  [[ "$header" == *GITCRYPT* ]]
}

# Returns success if the file is a standalone executable script (#! shebang)
_compiler_is_script() {
  [[ -r "$1" ]] || return 1
  local header=""
  IFS= read -r -u 0 -k 2 header < "$1" 2>/dev/null
  [[ "$header" == "#!" ]]
}

_compiler_should_skip_platform() {
  local file="$1"
  case "$file" in
    *.darwin.zsh) [[ "$OSTYPE" != darwin* ]] && return 0 ;;
    *.linux.zsh)  [[ "$OSTYPE" != linux* ]]  && return 0 ;;
  esac
  return 1
}

_compiler_should_defer() {
  [[ "$2" == "sync" || "$1" == *.nodefer.* ]] && return 1
  return 0
}

_compiler_process_file() {
  local file="$1" mode="$2"

  if _compiler_is_encrypted "$file" || _compiler_is_script "$file"; then
    skipped_files+=("$file")
    return
  fi
  if _compiler_should_skip_platform "$file"; then
    return
  fi

  local is_post=0
  [[ "$file" == *.post.* ]] && is_post=1

  if _compiler_should_defer "$file" "$mode"; then
    if (( is_post )); then
      defer_post_files+=("$file")
    else
      defer_files+=("$file")
    fi
  else
    if (( is_post )); then
      sync_post_files+=("$file")
    else
      sync_files+=("$file")
    fi
  fi
}

# Emits a file's content verbatim with a header comment.
# NOTE: Never indent emitted bodies — indenting corrupts multiline string
# literals and breaks heredoc terminators under zcompile.
# Usage: _compiler_emit_file <file>
_compiler_emit_file() {
  local file="$1"
  if [[ -r "$file" ]]; then
    print -r -- "### > $file"
    cat "$file"
    print ""
  else
    print -r -- "source ${(q)file}"
  fi
}

# --- Main ---

generate_static_loader() {
  zmodload -F zsh/datetime b:strftime p:EPOCHSECONDS 2>/dev/null
  local output_file="$STATIC_LOADER"
  local tmp_zsh="${output_file}.tmp.$$"
  local tmp_zwc="${output_file}.zwc.tmp.$$"
  local sync_files=() sync_post_files=() defer_files=() defer_post_files=() skipped_files=()

  for file in "$MODULES_DIR"/dependencies/**/*.zsh(N); do
    _compiler_process_file "$file" "sync"
  done
  for file in "$MODULES_DIR"/{public,private,goog}/**/*.zsh(N); do
    _compiler_process_file "$file" "defer"
  done

  local stamp=""
  if (( $+builtins[strftime] )); then
    strftime -s stamp '%Y-%m-%dT%H:%M:%S%z' "$EPOCHSECONDS"
  else
    stamp="$(date)"
  fi

  {
    print -r -- "### Generated at: $stamp"
    cat "${MODULES_DIR:h}/hooks.zsh"
    print ""
    print -r -- "zsh_pre_init"
    print ""

    for f in "${sync_files[@]}"; do
      _compiler_emit_file "$f"
    done

    # Synchronous post files are emitted at the end of the sync block
    for f in "${sync_post_files[@]}"; do
      _compiler_emit_file "$f"
    done

    print -r -- "zsh_post_init"
    print ""

    if (( ${#defer_files} || ${#defer_post_files} )); then
      print -r -- "_zsh_deferred_load() {"
      for f in "${defer_files[@]}"; do
        _compiler_emit_file "$f"
      done

      # Deferred post files are emitted at the absolute end of the deferred block
      for f in "${defer_post_files[@]}"; do
        _compiler_emit_file "$f"
      done
      print -r -- "}"
      print -r -- "zsh-defer _zsh_deferred_load"
    fi
  } >| "$tmp_zsh"

  if zcompile "$tmp_zsh"; then
    mv -f "${tmp_zsh}.zwc" "$tmp_zwc"
    mv -f "$tmp_zsh" "$output_file"
    [[ -f "$tmp_zwc" ]] && mv -f "$tmp_zwc" "${output_file}.zwc"
  else
    print -u2 -r -- "Error: zcompile failed for $tmp_zsh"
    rm -f "$tmp_zsh" "${tmp_zsh}.zwc" "$tmp_zwc"
    return 1
  fi
}
