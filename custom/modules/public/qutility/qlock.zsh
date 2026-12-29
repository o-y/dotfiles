# ==============================================================================
# qlock.zsh — File, Directory & Alias Permission / Immutability Locker
# ==============================================================================

typeset -gA _QLOCK_ALIASES
_QLOCK_ALIASES=(
  # Prevents installers from silently rewriting zshrc/zshenv
  "zsh" "~/.zshrc ~/.zshenv"
)

__qlock_alias_file() {
  REPLY="${XDG_CONFIG_HOME:-$HOME/.config}/qlock/aliases"
}

# Loads user-persisted aliases into caller's associative array (merges with defaults).
__qlock_load_aliases() {
  emulate -L zsh
  local target_map="$1"
  local -A merged=("${(@kv)_QLOCK_ALIASES}")
  local REPLY
  __qlock_alias_file
  if [[ -r "$REPLY" ]]; then
    local line key val
    while IFS= read -r line; do
      [[ -z "$line" || "$line" == \#* ]] && continue
      key="${line%%=*}"
      val="${line#*=}"
      [[ -n "$key" ]] && merged[$key]="$val"
    done < "$REPLY"
  fi
  set -A "$target_map" "${(@kv)merged}"
}

__qlock_usage() {
  local -i fd=${1:-1}
  local -A aliases
  __qlock_load_aliases aliases

  local alias_lines=""
  local k
  for k in "${(@ko)aliases}"; do
    alias_lines+=$'\n'"  ${(r:12:)k} -> ${aliases[$k]}"
  done

  _qlib_cli_help $fd "qlock" "File, directory & alias permission / immutability locker" \
    "qlock <on|off|toggle|status> [options] <target...>
qlock status
qlock alias <list|add|rm> [...]" \
"
Actions:
  on               Remove write permissions (chmod a-w; +uchg with -i)
  off              Restore write permissions (clears uchg automatically, chmod u+w)
  toggle           Flip lock state for each target
  status           Show lock state & mode (defaults to all aliases if no target)
  alias            Manage saved target aliases (list, add <name> <paths...>, rm <name>)

Options:
  -i, --immutable  Also set OS immutable flag (macOS 'chflags uchg' blocks mv/rm!)
  -R, --recursive  Apply lock/unlock recursively inside directories
  -q, --quiet      Suppress per-item success output
  -h, --help       Show this help message

Defined Aliases:${alias_lines}

Examples:
  qlock on -i zsh
  qlock status
  qlock off ~/.zshrc ~/.zshenv"
}

# Returns 0 if file $1 has OS immutable flag set (macOS uchg/schg or Linux +i).
__qlock_is_immutable() {
  emulate -L zsh
  if [[ "$OSTYPE" == darwin* ]]; then
    local flags=""
    flags="$(/usr/bin/stat -L -f '%Sf' -- "$1" 2>/dev/null)" || return 1
    [[ "$flags" == *uchg* || "$flags" == *schg* ]]
  elif [[ "$OSTYPE" == linux* ]] && (( $+commands[lsattr] )); then
    local out=""
    out="$(lsattr -d -- "$1" 2>/dev/null)" || return 1
    local col="${out%%[[:space:]]*}"
    [[ "$col" == *i* ]]
  else
    return 1
  fi
}

# Formats a single item's status line.
__qlock_print_status() {
  emulate -L zsh
  zmodload -F zsh/stat b:zstat 2>/dev/null
  local item="$1"
  local -A c
  _qlib_ansi_palette c 1

  local mode_str=""
  if (( $+builtins[zstat] )); then
    local -a st
    zstat -s -A st +mode -- "$item" 2>/dev/null && mode_str="${st[1]}"
  fi

  local -i imm=0
  __qlock_is_immutable "$item" && imm=1

  local display="${item/#$HOME/~}"
  local pad=""
  (( ${#display} < 34 )) && pad="${(l:$(( 34 - ${#display} )):: :)}"
  local badge label
  if (( imm )); then
    badge="${c[red]}${c[bold]}${c[err]}${c[reset]}"
    label="${c[red]}immutable ${c[reset]}"
  elif [[ -w "$item" ]]; then
    badge="${c[green]}${c[ok]}${c[reset]}"
    label="${c[green]}writable  ${c[reset]}"
  else
    badge="${c[yellow]}${c[err]}${c[reset]}"
    label="${c[yellow]}locked    ${c[reset]}"
  fi

  print -r -- "  ${badge} ${label} ${display}${pad} ${c[dim]}${mode_str}${c[reset]}"
}

__qlock_cmd_alias() {
  emulate -L zsh
  local sub="${1:-list}"
  (( $# )) && shift

  local REPLY
  __qlock_alias_file
  local file="$REPLY"

  case "$sub" in
    list)
      local -A aliases
      __qlock_load_aliases aliases
      local -A c
      _qlib_ansi_palette c 1
      local k
      for k in "${(@ko)aliases}"; do
        print -r -- "  ${c[cyan]}${(r:12:)k}${c[reset]} ${c[dim]}${c[arrow]}${c[reset]} ${aliases[$k]}"
      done
      return 0
      ;;
    add)
      if (( $# < 2 )); then
        _qlib_cli_err qlock "usage: qlock alias add <name> <path...>"
        return 1
      fi
      local name="$1"; shift
      if [[ "$name" == *=* || "$name" == *[[:space:]]* ]]; then
        _qlib_cli_err qlock "invalid alias name '$name'"
        return 1
      fi
      local -a resolved=()
      local p=""
      for p in "$@"; do
        p="${p/#\~/$HOME}"
        resolved+=("${p:a}")
      done
      local val="${(j: :)${(q)resolved}}"
      local -A saved=()
      if [[ -r "$file" ]]; then
        local line k v
        while IFS= read -r line; do
          [[ -z "$line" || "$line" == \#* ]] && continue
          k="${line%%=*}"; v="${line#*=}"
          [[ -n "$k" ]] && saved[$k]="$v"
        done < "$file"
      fi
      saved[$name]="$val"
      local out="" k
      for k in "${(@ko)saved}"; do
        out+="${k}=${saved[$k]}"$'\n'
      done
      _qlib_cache_write_atomic "$file" "$out" || {
        _qlib_cli_err qlock "failed to write alias file '$file'"
        return 1
      }
      _qlib_cli_ok "saved alias '${name}' -> ${val}"
      return 0
      ;;
    rm|remove|delete)
      if (( $# != 1 )); then
        _qlib_cli_err qlock "usage: qlock alias rm <name>"
        return 1
      fi
      local name="$1"
      local -A saved=()
      local -i found=0
      if [[ -r "$file" ]]; then
        local line k v
        while IFS= read -r line; do
          [[ -z "$line" || "$line" == \#* ]] && continue
          k="${line%%=*}"; v="${line#*=}"
          if [[ "$k" == "$name" ]]; then
            found=1
          elif [[ -n "$k" ]]; then
            saved[$k]="$v"
          fi
        done < "$file"
      fi
      if (( ! found )); then
        if [[ -n "${_QLOCK_ALIASES[$name]:-}" ]]; then
          _qlib_cli_err qlock "'${name}' is a built-in default alias and cannot be removed"
        else
          _qlib_cli_err qlock "saved alias '${name}' not found"
        fi
        return 1
      fi
      local out="" k
      for k in "${(@ko)saved}"; do
        out+="${k}=${saved[$k]}"$'\n'
      done
      _qlib_cache_write_atomic "$file" "$out" || return 1
      _qlib_cli_ok "removed alias '${name}'"
      return 0
      ;;
    -h|--help)
      __qlock_usage 1
      return 0
      ;;
    *)
      _qlib_cli_err qlock "unknown alias action '$sub' (expected: list, add, rm)"
      return 1
      ;;
  esac
}

qlock() {
  emulate -L zsh

  if (( $# == 0 )); then
    __qlock_usage 2
    return 1
  fi

  case "$1" in
    -h|--help|help)
      __qlock_usage 1
      return 0
      ;;
    alias)
      shift
      __qlock_cmd_alias "$@"
      return $?
      ;;
  esac

  local action="$1"
  shift

  case "$action" in
    on|off|toggle|status) ;;
    *)
      _qlib_cli_err qlock "unknown action '$action' (expected: on, off, toggle, status, alias)"
      __qlock_usage 2
      return 1
      ;;
  esac

  local -a opt_help opt_imm opt_rec opt_quiet
  if ! zparseopts -D -E -F -- \
    h=opt_help  -help=opt_help \
    i=opt_imm   -immutable=opt_imm \
    R=opt_rec   -recursive=opt_rec \
    q=opt_quiet -quiet=opt_quiet; then
    __qlock_usage 2
    return 1
  fi

  [[ "${1:-}" == "--" ]] && shift

  if (( $#opt_help )); then
    __qlock_usage 1
    return 0
  fi

  local -i use_imm=$(( $#opt_imm || ${QLOCK_IMMUTABLE:-0} ))
  local -i recursive=$#opt_rec
  local -i quiet=$#opt_quiet

  local -A aliases
  __qlock_load_aliases aliases

  # Bare 'qlock status' inspects all defined aliases
  local -a targets=("$@")
  if (( ! $#targets )); then
    if [[ "$action" == "status" ]]; then
      targets=("${(@ko)aliases}")
    else
      _qlib_cli_err qlock "missing target(s) for '$action'"
      __qlock_usage 2
      return 1
    fi
  fi

  # Expand aliases safely without glob-expanding literal filenames
  local -a paths=()
  local target raw_item
  for target in "${targets[@]}"; do
    if [[ -n "${aliases[$target]:-}" ]]; then
      local -a words=(${(z)aliases[$target]})
      for raw_item in "${words[@]}"; do
        raw_item="${(Q)raw_item}"
        raw_item="${raw_item/#\~/$HOME}"
        paths+=("$raw_item")
      done
    else
      paths+=("${target/#\~/$HOME}")
    fi
  done

  local -A c
  _qlib_ansi_palette c 1
  local -i failures=0
  local item effective_action
  local -a chmod_flags=() chflags_flags=() chattr_flags=()
  (( recursive )) && chmod_flags+=(-R) && chflags_flags+=(-R) && chattr_flags+=(-R)

  for item in "${paths[@]}"; do
    if [[ ! -e "$item" && ! -L "$item" ]]; then
      _qlib_cli_err qlock "'$item' does not exist"
      (( failures++ ))
      continue
    fi

    effective_action="$action"
    if [[ "$action" == "toggle" ]]; then
      if __qlock_is_immutable "$item" || [[ ! -w "$item" ]]; then
        effective_action="off"
      else
        effective_action="on"
      fi
    fi

    case "$effective_action" in
      on)
        if ! chmod "${chmod_flags[@]}" -- a-w "$item"; then
          _qlib_cli_err qlock "failed to chmod '$item'"
          (( failures++ ))
          continue
        fi
        local mode_note="a-w"
        if (( use_imm )); then
          if [[ "$OSTYPE" == darwin* ]] && (( $+commands[chflags] )); then
            if chflags "${chflags_flags[@]}" -- uchg "$item"; then
              mode_note="a-w, uchg"
            else
              _qlib_cli_warn qlock "chmod succeeded, but 'chflags uchg' failed for '$item'"
              (( failures++ ))
            fi
          elif [[ "$OSTYPE" == linux* ]] && (( $+commands[chattr] )); then
            if chattr "${chattr_flags[@]}" +i -- "$item"; then
              mode_note="a-w, +i"
            else
              _qlib_cli_warn qlock "chmod succeeded, but 'chattr +i' failed (may require sudo)"
              (( failures++ ))
            fi
          fi
        fi
        if (( ! quiet )); then
          _qlib_cli_ok "locked   ${c[cyan]}${item/#$HOME/~}${c[reset]} ${c[dim]}(${mode_note})${c[reset]}"
          if [[ -d "$item" ]] && (( ! recursive )); then
            _qlib_cli_hint "directory entries locked; pass -R to lock files inside"
          fi
        fi
        ;;
      off)
        # Always clear OS immutable flag first so chmod u+w succeeds
        if [[ "$OSTYPE" == darwin* ]] && (( $+commands[chflags] )); then
          if (( recursive )) || __qlock_is_immutable "$item"; then
            if ! chflags "${chflags_flags[@]}" -- nouchg "$item"; then
              _qlib_cli_err qlock "failed to clear immutable flag on '$item'"
              (( failures++ ))
              continue
            fi
          fi
        elif [[ "$OSTYPE" == linux* ]] && (( $+commands[chattr] )); then
          if (( use_imm || recursive )) || __qlock_is_immutable "$item"; then
            if ! chattr "${chattr_flags[@]}" -i -- "$item"; then
              _qlib_cli_err qlock "failed to clear immutable flag on '$item'"
              (( failures++ ))
              continue
            fi
          fi
        fi
        if ! chmod "${chmod_flags[@]}" -- u+w "$item"; then
          _qlib_cli_err qlock "failed to unlock '$item'"
          (( failures++ ))
          continue
        fi
        (( ! quiet )) && _qlib_cli_ok "unlocked ${c[cyan]}${item/#$HOME/~}${c[reset]} ${c[dim]}(u+w)${c[reset]}"
        ;;
      status)
        __qlock_print_status "$item"
        ;;
    esac
  done

  (( failures == 0 ))
}

##
## qlock — Zsh Completions
##
_qlock_targets() {
  local -A aliases
  __qlock_load_aliases aliases

  local -a alias_descs=()
  local k
  for k in "${(@ko)aliases}"; do
    alias_descs+=("${k}:${aliases[$k]}")
  done

  local -i ret=1
  if (( $#alias_descs )); then
    _describe -V -t aliases 'qlock alias' alias_descs && ret=0
  fi
  _files && ret=0
  return $ret
}

_qlock() {
  local context state state_descr line
  typeset -A opt_args

  _arguments -C \
    '(- *)'{-h,--help}'[Show usage]' \
    '1:action:->action' \
    '*::args:->args'

  case "$state" in
    action)
      _qlib_comp_values actions 'qlock action' \
        'on:Lock targets (remove write permissions)' \
        'off:Unlock targets (restore write permissions)' \
        'toggle:Flip lock state on targets' \
        'status:Show lock state and mode' \
        'alias:Manage saved target aliases'
      ;;
    args)
      case "${line[1]}" in
        alias)
          _arguments -C \
            '1:subcommand:->sub' \
            '*::alias_arg:->alias_arg'
          if [[ "$state" == "sub" ]]; then
            _qlib_comp_values alias-cmds 'alias command' \
              'list:Show all aliases' \
              'add:Save a named alias' \
              'rm:Remove a saved alias'
          elif [[ "$state" == "alias_arg" ]]; then
            if [[ "${line[1]}" == (rm|remove|delete) ]]; then
              local REPLY
              __qlock_alias_file
              local -a saved_names=()
              if [[ -r "$REPLY" ]]; then
                local ln k v
                while IFS= read -r ln; do
                  [[ -z "$ln" || "$ln" == \#* ]] && continue
                  k="${ln%%=*}"; v="${ln#*=}"
                  [[ -n "$k" ]] && saved_names+=("${k}:${v}")
                done < "$REPLY"
              fi
              if (( $#saved_names )); then
                _describe -V -t aliases 'saved qlock alias' saved_names
              else
                _message -e aliases 'no saved aliases'
              fi
            elif [[ "${line[1]}" == "add" ]]; then
              _arguments '1:alias name:' '*:path:_files'
            fi
          fi
          ;;
        on|off|toggle|status)
          _arguments -S \
            '(- *)'{-h,--help}'[Show usage]' \
            '(-i --immutable)'{-i,--immutable}'[Also toggle OS immutable flag (uchg/+i)]' \
            '(-R --recursive)'{-R,--recursive}'[Apply recursively inside directories]' \
            '(-q --quiet)'{-q,--quiet}'[Suppress per-item output]' \
            '*:target:_qlock_targets'
          ;;
      esac
      ;;
  esac
}
if (( $+functions[compdef] )); then compdef _qlock qlock; fi
