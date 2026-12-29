# ==============================================================================
# qcp.zsh — Quick Network Copy (rsync + SSH ControlMaster + Async Completions)
# ==============================================================================

# Time in seconds before a cached remote listing is refreshed in the background
typeset -g QCP_REMOTE_CACHE_TTL=30

# Max wait time (seconds) for an uncached remote listing during Tab completion
typeset -g QCP_REMOTE_WAIT=1.5

# Max wait time (seconds) during zsh-autocomplete's live dropdown
typeset -g QCP_REMOTE_WAIT_LIVE=0.35

# Enable SSH ControlMaster multiplexing by default (1=on, 0=off)
typeset -g QCP_SSH_MUX=1

__qcp_usage() {
  local -i fd=${1:-1}
  _qlib_cli_help $fd "qcp" "Quick network copy over SSH/rsync with async remote completions" \
    "qcp push [options] <remote> <local-path> [remote-path]
qcp pull [options] <remote> <remote-path> [local-path]
qcp push [options] -d <remote-dest> <remote> <local-path...>
qcp pull [options] -d <local-dest>  <remote> <remote-path...>
qcp clear-cache" \
"
Defaults:
  [remote-path] on push defaults to '~'
  [local-path]  on pull defaults to '.'
  Uses rsync -avhP (recursive archive, no --delete unless requested).
  Trailing slash note: 'dir' copies the folder; 'dir/' copies its contents.

Options:
  -n, --dry-run         Simulate transfer (-n --itemize-changes)
  -z, --compress        Compress file data during transfer
  -d, --dest=<path>     Explicit destination (enables multi-source transfers)
  -x, --exclude=<pat>   Exclude pattern (repeatable)
  -c, --checksum        Compare by checksum instead of mod-time & size
      --delete          Delete extraneous files from destination
      --bwlimit=<rate>  Limit bandwidth (e.g. 5000 or 5M)
      --no-mux          Disable SSH ControlMaster multiplexing
  -h, --help            Show this help message
  -- [rsync-args...]    Pass additional raw flags directly to rsync

Examples:
  qcp push prod ./dist ~/app
  qcp push -n --delete prod ./site/ /var/www/html/
  qcp pull -z prod ~/logs/app.log ."
}

# Escapes a remote path for the remote shell while preserving a leading ~/
# or ~user/ so the remote shell still expands tilde. Sets REPLY.
__qcp_quote_remote_path() {
  emulate -L zsh
  setopt extended_glob
  local -a match mbegin mend
  local p="$1"
  if [[ "$p" == "~" || "$p" == "~/" ]]; then
    REPLY="$p"
    return 0
  fi
  local tilde="" rest="$p"
  if [[ "$p" == (#b)(\~[A-Za-z0-9._-]#/)(*) ]]; then
    tilde="${match[1]}"
    rest="${match[2]}"
  fi
  if [[ -z "$rest" ]]; then
    REPLY="$tilde"
  else
    REPLY="${tilde}${(q)rest}"
  fi
}

# Builds reusable SSH ControlMaster args into caller's 'ssh_mux_args' array.
__qcp_ssh_mux_args() {
  emulate -L zsh
  local target_arr="$1"
  local -a args=()
  if (( ${QCP_SSH_MUX:-1} )); then
    local REPLY
    _qlib_cache_dir qcp
    local mux_dir="${REPLY}/mux"
    if _qlib_cache_mkdir "$mux_dir"; then
      chmod 700 -- "$mux_dir" 2>/dev/null
      args=(
        -o ControlMaster=auto
        -o ControlPersist=60s
        -o "ControlPath=${mux_dir}/%C"
      )
    fi
  fi
  set -A "$target_arr" "${args[@]}"
}

# Returns 0 if installed rsync supports --info=progress2 (rsync >= 3.1).
__qcp_rsync_has_progress2() {
  emulate -L zsh
  if [[ -z "${_QCP_RSYNC_P2_CACHED:-}" ]]; then
    local help_out=""
    help_out="$(rsync --help 2>/dev/null)"
    if [[ "$help_out" == *"--info="* ]]; then
      typeset -g _QCP_RSYNC_P2_CACHED=1
    else
      typeset -g _QCP_RSYNC_P2_CACHED=0
    fi
  fi
  (( _QCP_RSYNC_P2_CACHED ))
}

qcp() {
  emulate -L zsh
  zmodload -F zsh/datetime p:EPOCHREALTIME 2>/dev/null

  if (( $# == 0 )); then
    __qcp_usage 2
    return 1
  fi

  case "$1" in
    -h|--help|help)
      __qcp_usage 1
      return 0
      ;;
    clear-cache|--clear-cache)
      local REPLY
      _qlib_cache_dir qcp
      _qlib_cache_remove "$REPLY"
      _qlib_cli_ok "cleared qcp remote cache"
      return 0
      ;;
  esac

  local action="$1"
  shift

  if [[ "$action" != "push" && "$action" != "pull" ]]; then
    _qlib_cli_err qcp "unknown action '$action' (expected: push, pull, clear-cache)"
    __qcp_usage 2
    return 1
  fi

  local -a opt_help opt_dry opt_compress opt_dest opt_exclude opt_checksum opt_delete opt_bwlimit opt_nomux
  if ! zparseopts -D -E -F -- \
    h=opt_help       -help=opt_help \
    n=opt_dry        -dry-run=opt_dry \
    z=opt_compress   -compress=opt_compress \
    d:=opt_dest      -dest:=opt_dest \
    x+:=opt_exclude  -exclude+:=opt_exclude \
    c=opt_checksum   -checksum=opt_checksum \
    -delete=opt_delete \
    -bwlimit:=opt_bwlimit \
    -no-mux=opt_nomux; then
    __qcp_usage 2
    return 1
  fi

  if (( $#opt_help )); then
    __qcp_usage 1
    return 0
  fi

  # Split positional arguments and optional '--' raw rsync pass-through args
  local -a pos=() extra_rsync=()
  local -i sep_idx=${argv[(i)--]}
  if (( sep_idx <= $# )); then
    pos=("${(@)argv[1,sep_idx-1]}")
    extra_rsync=("${(@)argv[sep_idx+1,-1]}")
  else
    pos=("$@")
  fi

  if (( $#pos < 2 )); then
    _qlib_cli_err qcp "expected <remote> and <source> path"
    __qcp_usage 2
    return 1
  fi

  local remote="${pos[1]}"
  if [[ -z "$remote" || "$remote" == -* ]]; then
    _qlib_cli_err qcp "invalid remote host '$remote'"
    return 1
  fi

  local -a sources=()
  local dest=""

  if (( $#opt_dest )); then
    dest="${opt_dest[-1]#=}"
    if [[ -z "$dest" ]]; then
      _qlib_cli_err qcp "-d/--dest requires a non-empty destination path"
      return 1
    fi
    sources=("${(@)pos[2,-1]}")
  else
    if (( $#pos == 2 )); then
      sources=("${pos[2]}")
      [[ "$action" == "push" ]] && dest="~" || dest="."
    elif (( $#pos == 3 )); then
      sources=("${pos[2]}")
      dest="${pos[3]}"
    else
      _qlib_cli_err qcp "too many positional arguments (${#pos}); refusing to guess destination"
      _qlib_cli_hint "for multiple sources, pass -d <dest>: qcp ${action} -d <dest> ${remote} <src1> <src2>..."
      return 1
    fi
  fi

  if (( ! $+commands[rsync] )); then
    _qlib_cli_err qcp "'rsync' is required but was not found in PATH"
    return 1
  fi

  # Validate local sources before connecting over SSH
  if [[ "$action" == "push" ]]; then
    local s
    for s in "${sources[@]}"; do
      if [[ ! -e "$s" && ! -L "$s" ]]; then
        _qlib_cli_err qcp "local path not found: '$s'"
        return 1
      fi
    done
  fi

  local -a rsync_opts=(-avh)
  if __qcp_rsync_has_progress2; then
    rsync_opts+=(--partial --info=progress2)
  else
    rsync_opts+=(-P)
  fi

  (( $#opt_dry ))      && rsync_opts+=(-n --itemize-changes)
  (( $#opt_compress )) && rsync_opts+=(-z)
  (( $#opt_checksum )) && rsync_opts+=(-c)
  (( $#opt_delete ))   && rsync_opts+=(--delete)
  if (( $#opt_bwlimit )); then
    rsync_opts+=(--bwlimit="${opt_bwlimit[-1]#=}")
  fi

  local -i i
  for (( i = 1; i <= $#opt_exclude; i += 2 )); do
    local pat="${opt_exclude[i+1]}"
    rsync_opts+=(--exclude="${pat#=}")
  done

  if (( ! $#opt_nomux && ${QCP_SSH_MUX:-1} )); then
    local -a mux_args=()
    __qcp_ssh_mux_args mux_args
    if (( $#mux_args )); then
      rsync_opts+=(-e "ssh ${(j: :)${(qq)mux_args}}")
    fi
  fi

  (( $#extra_rsync )) && rsync_opts+=("${extra_rsync[@]}")

  local -A c
  _qlib_ansi_palette c 1
  local src_summary="${sources[1]}"
  (( $#sources > 1 )) && src_summary="${sources[1]} (+$(( $#sources - 1 )) more)"

  (( $#opt_dry )) && _qlib_cli_banner "qcp ${action} Dry Run"
  (( $#opt_delete )) && _qlib_cli_warn qcp "--delete enabled: extraneous destination files will be removed"

  local -F t0=$EPOCHREALTIME
  local -i rc=0
  local REPLY

  if [[ "$action" == "push" ]]; then
    _qlib_cli_step "qcp push" "${src_summary} ${c[dim]}${c[arrow]}${c[reset]} ${c[magenta]}${remote}:${dest}${c[reset]}"
    local -a safe_sources=()
    local s=""
    for s in "${sources[@]}"; do
      [[ "$s" != /* && "$s" == *:* ]] && s="./$s"
      safe_sources+=("$s")
    done
    __qcp_quote_remote_path "$dest"
    rsync "${rsync_opts[@]}" -- "${safe_sources[@]}" "${remote}:${REPLY}"
    rc=$?
  else
    _qlib_cli_step "qcp pull" "${c[magenta]}${remote}:${src_summary}${c[reset]} ${c[dim]}${c[arrow]}${c[reset]} ${dest}"
    local -a remote_specs=()
    local s="" safe_dest="$dest"
    [[ "$safe_dest" != /* && "$safe_dest" == *:* ]] && safe_dest="./$safe_dest"
    for s in "${sources[@]}"; do
      __qcp_quote_remote_path "$s"
      remote_specs+=("${remote}:${REPLY}")
    done
    rsync "${rsync_opts[@]}" -- "${remote_specs[@]}" "$safe_dest"
    rc=$?
  fi

  local -F elapsed=$(( EPOCHREALTIME - t0 ))
  _qlib_cli_fmt_duration "$elapsed"
  local dur="$REPLY"

  if (( rc == 0 )); then
    local done_verb="synced"
    (( $#opt_dry )) && done_verb="dry run complete"
    _qlib_cli_ok "${done_verb} ${c[dim]}in ${dur}${c[reset]}"
  else
    _qlib_cli_err qcp "rsync failed (exit ${rc}) after ${dur}"
  fi
  return $rc
}

##
## qcp — Pure-Zsh SSH Config Host Parser (Zero Forks)
##
_qcp_ssh_hosts() {
  emulate -L zsh
  setopt extended_glob
  local -a match mbegin mend

  local target_arr="$1"
  local -a files=("$HOME/.ssh/config")
  local -A seen_files=() host_user=() host_name=()
  local -a host_order=()

  local cfg line key rest token pat inc_file hn u h
  local -a current_hosts=()
  local -i idx=1

  while (( idx <= $#files )); do
    cfg="${files[idx++]}"
    cfg="${cfg/#\~/$HOME}"
    [[ -f "$cfg" && -r "$cfg" && -z "${seen_files[$cfg]:-}" ]] || continue
    seen_files[$cfg]=1
    current_hosts=()

    while IFS= read -r line; do
      # Strip comments and leading/trailing whitespace
      line="${line%%\#*}"
      line="${${line##[[:space:]]#}%%[[:space:]]#}"
      [[ -z "$line" ]] && continue

      # Split first keyword and remainder (supports '=' or whitespace)
      if [[ "$line" == (#b)([^[:space:]=]##)([[:space:]]#=[[:space:]]#|[[:space:]]##)(*) ]]; then
        key="${match[1]:l}"
        rest="${match[3]}"
      else
        continue
      fi

      case "$key" in
        include)
          for pat in ${(z)rest}; do
            pat="${(Q)pat}"
            pat="${pat/#\~/$HOME}"
            [[ "$pat" == /* ]] || pat="$HOME/.ssh/$pat"
            for inc_file in ${~pat}(N); do
              files+=("$inc_file")
            done
          done
          ;;
        host)
          current_hosts=()
          for token in ${(z)rest}; do
            token="${(Q)token}"
            [[ "$token" == *[*?!]* || -z "$token" ]] && continue
            current_hosts+=("$token")
            if (( ! ${host_order[(Ie)$token]} )); then
              host_order+=("$token")
            fi
          done
          ;;
        hostname)
          hn="${(Q)${rest%%[[:space:]]*}}"
          for h in "${current_hosts[@]}"; do
            [[ -z "${host_name[$h]:-}" ]] && host_name[$h]="$hn"
          done
          ;;
        user)
          u="${(Q)${rest%%[[:space:]]*}}"
          for h in "${current_hosts[@]}"; do
            [[ -z "${host_user[$h]:-}" ]] && host_user[$h]="$u"
          done
          ;;
      esac
    done < "$cfg"
  done

  local -a results=()
  local desc
  for h in "${host_order[@]}"; do
    desc=""
    if [[ -n "${host_user[$h]:-}" && -n "${host_name[$h]:-}" ]]; then
      desc="${host_user[$h]}@${host_name[$h]}"
    elif [[ -n "${host_name[$h]:-}" ]]; then
      desc="${host_name[$h]}"
    elif [[ -n "${host_user[$h]:-}" ]]; then
      desc="${host_user[$h]}"
    fi
    if [[ -n "$desc" ]]; then
      results+=("${h//:/\\:}:${desc}")
    else
      results+=("${h//:/\\:}")
    fi
  done

  set -A "$target_arr" "${results[@]}"
}

##
## qcp — Remote SSH Async File Fetcher (Stale-While-Revalidate)
##
_qcp_remote_fetch() {
  emulate -L zsh
  setopt extended_glob no_monitor no_bg_nice
  local -a match mbegin mend
  zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null
  zmodload -i zsh/zselect 2>/dev/null

  local host="$1" dir="$2" REPLY
  [[ -n "$host" && "$host" != -* ]] || return 1

  _qlib_cache_key_path qcp "${host}:${dir}" || return 1
  local cache="$REPLY"

  _qlib_cache_is_fresh "$cache" "$QCP_REMOTE_CACHE_TTL" && return 0
  _qlib_cache_is_fresh "${cache}.lock" 10 && return 0

  _qlib_cache_mkdir "${cache:h}" || return 1
  print -r -- "$EPOCHSECONDS" >| "${cache}.lock"

  local cmd="ls -1ApL 2>/dev/null"
  if [[ -n "$dir" ]]; then
    local tilde="" rest="$dir"
    if [[ "$dir" == (#b)(\~[A-Za-z0-9._-]#/)(*) ]]; then
      tilde="${match[1]}"
      rest="${match[2]}"
    fi
    cmd="cd -- ${tilde}${rest:+${(qq)rest}} 2>/dev/null && $cmd"
  fi

  local -a ssh_extra=()
  __qcp_ssh_mux_args ssh_extra
  local ssh_extra_str="${(j: :)${(qq)ssh_extra}}"

  local sentinel="${cache}.detached.$$"
  local -a detach=()
  if (( $+commands[setsid] )); then
    detach=(setsid)
  elif (( $+commands[perl] )); then
    detach=(perl -MPOSIX -e 'POSIX::setsid(); open(F, ">", shift) and close(F); exec @ARGV' "$sentinel")
    rm -f -- "$sentinel" 2>/dev/null
  fi

  local script='
    listing=$(ssh -n -o BatchMode=yes -o ConnectTimeout=3 '"${ssh_extra_str}"' -- "$1" "$2" 2>/dev/null)
    rc=$?
    printf "%s\t%s\n%s\n" "$(date +%s)" "$rc" "$listing" > "$3.tmp.$$" && mv -f "$3.tmp.$$" "$3"
    rm -f "$3.lock"
  '

  setopt local_traps
  trap '' HUP INT QUIT TERM
  (
    exec "${detach[@]}" /bin/sh -c "$script" qcp "$host" "$cmd" "$cache"
  ) </dev/null &>/dev/null &!

  if (( $+commands[perl] && ! $+commands[setsid] )); then
    local -i ticks=40
    while (( ticks-- > 0 )) && [[ ! -e "$sentinel" ]]; do
      zselect -t 1
    done
    rm -f -- "$sentinel" 2>/dev/null
  fi
  return 0
}

_qcp_remote_files() {
  emulate -L zsh
  setopt extended_glob
  zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null
  zmodload -i zsh/zselect 2>/dev/null

  local target_host="$1" msg="$2"
  if [[ -z "$target_host" ]]; then
    _message -e remote-files "$msg"
    return 1
  fi

  # Guard unclosed quotes cleanly when unquoting PREFIX
  local word="$PREFIX"
  if [[ -z "$QIPREFIX" ]]; then
    word="${(Q)word}" 2>/dev/null || word="$PREFIX"
  fi
  local name="${word##*/}"
  local dir="${word[1,$#word-$#name]}"

  local REPLY
  if ! _qlib_cache_key_path qcp "${target_host}:${dir}"; then
    _message -e remote-files "$msg"
    return 1
  fi
  local cache="$REPLY"

  local -i has_stale=0
  [[ -r "$cache" ]] && has_stale=1

  # Trigger background refresh if missing or expired
  _qcp_remote_fetch "$target_host" "$dir"

  # Stale-while-revalidate: if stale cache exists, serve immediately!
  # Otherwise wait briefly (shorter in live zsh-autocomplete dropdown).
  if (( ! has_stale )); then
    local -F max_wait=$QCP_REMOTE_WAIT
    _qlib_comp_is_live && max_wait=$QCP_REMOTE_WAIT_LIVE
    local ticks_str
    printf -v ticks_str '%.0f' $(( max_wait * 20.0 ))
    local -i ticks=$ticks_str

    while (( ticks-- > 0 )) && [[ ! -r "$cache" ]] && [[ -e "${cache}.lock" ]]; do
      zselect -t 5
    done
  fi

  if [[ ! -r "$cache" ]]; then
    _message -e remote-files "${msg} (fetching from ${target_host}...)"
    return 1
  fi

  local -a entries=("${(@f)$(<$cache)}")
  local header="${entries[1]:-}"
  local ssh_rc="${header#*$'\t'}"
  entries=("${(@)entries[2,-1]}")
  entries=("${(@)entries:#}")
  [[ "$name" == .* ]] || entries=("${(@)entries:#.*}")

  if (( ! $#entries )); then
    if [[ "$ssh_rc" == <-> && $ssh_rc -ne 0 ]]; then
      _message -e remote-files "${msg} (SSH to ${target_host} failed or timed out)"
    else
      _message -e remote-files "${msg} (empty directory)"
    fi
    return 1
  fi

  local -a dirs=("${(@M)entries:#*/}") files=("${(@)entries:#*/}")
  local -a dir_names=("${(@)dirs%/}")

  compset -P '*/'

  local -a expl
  local -i ret=1
  _comp_colors=( "(remote-dirs)=*=38;5;38" "${_comp_colors[@]}" )
  if (( $#dir_names )); then
    _description remote-dirs expl "$msg"
    compadd "$expl[@]" -S/ -q -d dirs -a dir_names && ret=0
  fi
  if (( $#files )); then
    _description remote-files expl "$msg"
    compadd "$expl[@]" -a files && ret=0
  fi
  return ret
}

##
## qcp — Zsh Completions
##
_qcp() {
  local context state state_descr line
  typeset -A opt_args

  _arguments -C \
    '(- *)'{-h,--help}'[Show usage]' \
    '1:action:->action' \
    '*::args:->args'

  case "$state" in
    action)
      _qlib_comp_values actions 'qcp action' \
        'push:Copy LOCAL path -> REMOTE' \
        'pull:Copy REMOTE path -> LOCAL' \
        'clear-cache:Clear cached SSH remote listings'
      ;;
    args)
      local action="${line[1]}"
      [[ "$action" == "clear-cache" ]] && return 0

      _arguments -S -C \
        '(- *)'{-h,--help}'[Show usage]' \
        '(-n --dry-run)'{-n,--dry-run}'[Simulate transfer without copying]' \
        '(-z --compress)'{-z,--compress}'[Compress data during transfer]' \
        '(-d --dest)'{-d+,--dest=}'[Explicit destination (enables multi-source)]:destination:->dest_opt' \
        '*'{-x+,--exclude=}'[Exclude pattern]:pattern:' \
        '(-c --checksum)'{-c,--checksum}'[Compare by checksum]' \
        '--delete[Delete extraneous destination files]' \
        '--bwlimit=[Limit transfer bandwidth]:rate:(500 1000 5000 10M)' \
        '--no-mux[Disable SSH ControlMaster multiplexing]' \
        '1:remote host:->host' \
        '2:source path:->src' \
        '*:path:->extra_pos'

      local target_host="${line[1]:-}"
      local has_dest=0
      (( $+opt_args[-d] || $+opt_args[--dest] )) && has_dest=1
      if [[ "$state" == "extra_pos" ]]; then
        if (( has_dest )); then
          state="src"
        elif (( ${#line} <= 3 )); then
          state="dst"
        else
          return 0
        fi
      fi
      case "$state" in
        host)
          local -a hosts=()
          _qcp_ssh_hosts hosts
          if (( $#hosts )); then
            _describe -V -t hosts 'remote host' hosts
            # Pre-warm remote home listing once host matches completely
            local h
            for h in "${hosts[@]}"; do
              if [[ "${h%%:*}" == "${PREFIX}" ]]; then
                _qcp_remote_fetch "${PREFIX}" ""
                break
              fi
            done
          else
            _message -e hosts 'remote host'
          fi
          ;;
        src)
          if [[ "$action" == "push" ]]; then
            [[ -n "$target_host" ]] && _qcp_remote_fetch "$target_host" ""
            _files
          else
            _qcp_remote_files "$target_host" "REMOTE source path to pull"
          fi
          ;;
        dst|dest_opt)
          if [[ "$action" == "push" ]]; then
            _qcp_remote_files "$target_host" "REMOTE destination path (defaults to ~)"
          else
            _files
          fi
          ;;
      esac
      ;;
  esac
}
if (( $+functions[compdef] )); then compdef _qcp qcp; fi
