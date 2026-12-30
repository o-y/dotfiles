# ==============================================================================
# Fast-Path Tmux Auto-Attach
# ==============================================================================

# Enter tmux before loading the full shell when enabled and running in an
# interactive TTY outside tmux / IDE / dumb terminals (skipped for `zsh -c`).
if [[ -o interactive && -z "${TMUX-}" && -z "${ZSH_EXECUTION_STRING-}" \
      && -t 0 && -t 1 && "${TERM-}" != "dumb" \
      && "${TERM_PROGRAM-}" != "vscode" \
      && "${TERMINAL_EMULATOR-}" != "JetBrains-JediTerm" \
      && -e "$HOME/.execute-tmux-on-init" ]]; then
  () {
    emulate -L zsh
    local tmux_bin="" candidate
    for candidate in /opt/homebrew/bin/tmux /usr/local/bin/tmux "$HOME/.local/bin/tmux"; do
      if [[ -x "$candidate" && ! -d "$candidate" ]]; then
        tmux_bin="$candidate"
        break
      fi
    done
    if [[ -z "$tmux_bin" ]] && (( $+commands[tmux] )); then
      tmux_bin="$commands[tmux]"
    fi
    [[ -n "$tmux_bin" ]] || return 0

    # Ensure tmux server inherits Homebrew/user tool bins and EDITOR so TPM
    # plugins and run-shell helpers work even on a fresh login server launch.
    local -a extra_bins=()
    (( ${path[(Ie)${tmux_bin:h}]} )) || extra_bins+=("${tmux_bin:h}")
    [[ -d /opt/homebrew/bin ]] && extra_bins+=(/opt/homebrew/bin /opt/homebrew/sbin)
    [[ -d "$HOME/.cargo/bin" ]] && extra_bins+=("$HOME/.cargo/bin")
    typeset -gU path
    (( ${#extra_bins} )) && path=("${extra_bins[@]}" "${path[@]}")
    export EDITOR="${EDITOR:-nvim}"

    local -a v=(A E I O U)
    local -a c=(B C D F G H J K L M N P Q R S T V W X Y Z)
    local name="${c[$(( RANDOM % 21 + 1 ))]}${v[$(( RANDOM % 5 + 1 ))]}${c[$(( RANDOM % 21 + 1 ))]}${v[$(( RANDOM % 5 + 1 ))]}"

    if [[ -e "$HOME/.kill-session-on-tmux-exit" ]]; then
      exec "$tmux_bin" new-session -s "$name"
    else
      "$tmux_bin" new-session -s "$name"
    fi
  }
fi


# ==============================================================================
# Configuration
# ==============================================================================

STATIC_LOADER="$HOME/.zsh_static_loader.zsh"
STATIC_LOADER_DEFER="$HOME/.zsh_static_loader_defer.zsh"
EAGERLY_INIT_DOTFILES="$HOME/.eagerly_init_zsh_static_loader"
WATCHER_ENABLED_FLAG="$HOME/.zsh_watcher_enabled"

: "${DOTFILES_RUNTIME_DIR:=${XDG_RUNTIME_DIR:+${XDG_RUNTIME_DIR%/}/dotfiles}}"
: "${DOTFILES_RUNTIME_DIR:=/tmp/dotfiles-${UID}}"
[[ "$DOTFILES_RUNTIME_DIR" != "/" ]] && DOTFILES_RUNTIME_DIR="${DOTFILES_RUNTIME_DIR%/}"
WATCHER_LOCK_FILE="${DOTFILES_RUNTIME_DIR}/watch.lock"
WATCHER_READY_FILE="${DOTFILES_RUNTIME_DIR}/watch.ready"
WATCHER_PID_FILE="${DOTFILES_RUNTIME_DIR}/watch.pid"
REBUILD_LOCK_FILE="${ZSH_COMPILER_LOCK_FILE:-${DOTFILES_RUNTIME_DIR}/rebuild.lock}"

_DOTFILES_INIT_SCRIPT="${${(%):-%x}:A}"


# ==============================================================================
# Cache Management
# ==============================================================================

# Populates $reply with watched source files/dirs newer than $STATIC_LOADER.
_zsh_find_stale_sources() {
  emulate -L zsh -o extended_glob

  local custom_dir="${_DOTFILES_INIT_SCRIPT:h}"
  local modules_dir="${custom_dir}/modules"
  local prune='(^(.pixi|.build|.git|.pytest_cache|node_modules|__pycache__)/)#'

  local -a watched=(
    "${custom_dir}/hooks.zsh"
    "${custom_dir}/compiler.zsh"
    "$_DOTFILES_INIT_SCRIPT"
    "$modules_dir"
    "$modules_dir"/(dependencies|public|private|goog)(N-/)
    "$modules_dir"/(dependencies|public|private|goog)/${~prune}^(.pixi|.build|.git|.pytest_cache|node_modules|__pycache__)(N-/)
    "$modules_dir"/(dependencies|public|private|goog)/${~prune}*.zsh(N-.)
  )

  reply=()
  local f
  for f in "${watched[@]}"; do
    [[ "$f" -nt "$STATIC_LOADER" ]] && reply+=("$f")
  done
  return 0
}

# Rebuilds the static loader in an isolated subshell so compiler helpers never
# pollute the live shell; forwards optional flags (e.g. --quarantine).
_rebuild_loader() {
  local custom_dir="${_DOTFILES_INIT_SCRIPT:h}"
  (
    STATIC_LOADER="$STATIC_LOADER"
    STATIC_LOADER_DEFER="$STATIC_LOADER_DEFER"
    MODULES_DIR="${custom_dir}/modules"
    DOTFILES_RUNTIME_DIR="$DOTFILES_RUNTIME_DIR"
    ZSH_COMPILER_LOCK_FILE="$REBUILD_LOCK_FILE"
    source "${custom_dir}/compiler.zsh" &&
    generate_static_loader "$@"
  )
}

# Returns 0 if the pure-Zsh watcher holds its kernel flock (immune to PID reuse
# and unwritable/foreign lock files).
_zsh_watcher_alive() {
  emulate -L zsh
  [[ ! -L "$DOTFILES_RUNTIME_DIR" && -d "$DOTFILES_RUNTIME_DIR" && -O "$DOTFILES_RUNTIME_DIR" ]] || return 1
  [[ ! -L "$WATCHER_LOCK_FILE" && -f "$WATCHER_LOCK_FILE" && -w "$WATCHER_LOCK_FILE" && -O "$WATCHER_LOCK_FILE" ]] || return 1
  if zmodload -F zsh/system b:zsystem 2>/dev/null; then
    local probe_fd="" rc=0
    zsystem flock -t 0.001 -f probe_fd "$WATCHER_LOCK_FILE" 2>/dev/null || rc=$?
    if (( rc == 0 )); then
      zsystem flock -u "$probe_fd" 2>/dev/null
      return 1
    fi
    (( rc == 2 ))
    return $?
  fi
  local pid=""
  [[ -r "$WATCHER_PID_FILE" ]] && pid="$(<"$WATCHER_PID_FILE")"
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

_notify_zle() {
  emulate -L zsh
  local msg="$1"
  if (( $+functions[zsh-defer] )); then
    zsh-defer -a -c "zle && zle -M ${(q)msg}"
  elif zle 2>/dev/null; then
    zle -M "$msg"
  fi
  return 0
}

TRAPUSR1() {
  typeset -g _ZSH_LOADER_SESSION_FAILED=0
  _notify_zle "[dotfiles] zsh cache regenerated — run 'dotfiles reload' to apply"
  return 0
}

TRAPUSR2() {
  typeset -g _ZSH_LOADER_SESSION_FAILED=1
  _notify_zle "[dotfiles] zsh cache rebuild FAILED (previous cache kept) — run 'dotfiles errors' to inspect"
  return 0
}

_check_and_rebuild() {
  emulate -L zsh
  local is_sync="$1"
  local -a reply=()

  # Wait for any in-flight rebuild (e.g. from dotfiles-watch) before re-checking
  # staleness so concurrent shells never duplicate compilation work.
  if [[ ! -L "$DOTFILES_RUNTIME_DIR" && -d "$DOTFILES_RUNTIME_DIR" && -O "$DOTFILES_RUNTIME_DIR" \
        && ! -L "$REBUILD_LOCK_FILE" && -f "$REBUILD_LOCK_FILE" && -O "$REBUILD_LOCK_FILE" ]] \
     && zmodload -F zsh/system b:zsystem 2>/dev/null; then
    local lock_fd=""
    if zsystem flock -f lock_fd "$REBUILD_LOCK_FILE" 2>/dev/null; then
      zsystem flock -u "$lock_fd" 2>/dev/null
    fi
    if [[ -f "$WATCHER_READY_FILE" ]] && _zsh_watcher_alive; then
      return 0
    fi
  fi

  _zsh_find_stale_sources
  (( ${#reply} == 0 )) && return 0

  if [[ "$is_sync" == (1|true) ]]; then
    print -u2 -r -- "[dotfiles] zsh-load cache is out-of-date; regenerating synchronously..."
    if ! _rebuild_loader; then
      print -u2 -r -- "[dotfiles] Rebuild failed; continuing with previous cache."
      return 1
    fi
    return 0
  else
    local log_file="$HOME/.zsh_loader_regen.log"
    zmodload -F zsh/datetime b:strftime p:EPOCHSECONDS 2>/dev/null
    local ts=""
    if (( $+builtins[strftime] )); then
      strftime -s ts '%Y-%m-%dT%H:%M:%S' "${EPOCHSECONDS:-0}"
    else
      ts="$(date '+%Y-%m-%dT%H:%M:%S')"
    fi

    if _rebuild_loader 2>/dev/null; then
      print -r -- "[$ts] zsh-load cache regenerated (sources changed) — run 'dotfiles reload' to apply" \
        >>! "$log_file"
      kill -USR1 $$ 2>/dev/null
    else
      print -r -- "[$ts] zsh-load cache rebuild FAILED (previous cache preserved) — run 'dotfiles errors' to inspect" \
        >>! "$log_file"
      kill -USR2 $$ 2>/dev/null
    fi
  fi
}

# Starts the pure-Zsh background cache watcher in a detached session.
_zsh_start_watcher() {
  local custom_dir="${_DOTFILES_INIT_SCRIPT:h}"
  [[ -r "${custom_dir}/compiler.zsh" ]] || return 1
  DOTFILES_RUNTIME_DIR="$DOTFILES_RUNTIME_DIR" \
    zsh -f -c 'source "$1/compiler.zsh" && watch_static_loader "$1"' \
    dotfiles-watch "$custom_dir" </dev/null >/dev/null 2>&1 &!
}

# Idle hook registered by hooks.zsh to verify watcher health or check staleness.
_zsh_check_stale_loader() {
  emulate -L zsh
  if [[ -f "$WATCHER_READY_FILE" ]]; then
    if _zsh_watcher_alive; then
      return 0
    fi
    [[ ! -L "$DOTFILES_RUNTIME_DIR" && -O "$DOTFILES_RUNTIME_DIR" ]] \
      && rm -f "$WATCHER_READY_FILE" "$WATCHER_PID_FILE"
  fi

  if [[ -f "$WATCHER_ENABLED_FLAG" ]] \
     && zmodload -F zsh/stat b:zstat 2>/dev/null \
     && zmodload -F zsh/zselect b:zselect 2>/dev/null \
     && zmodload -F zsh/system b:zsystem 2>/dev/null; then
    _zsh_watcher_alive || _zsh_start_watcher
    return 0
  fi

  [[ -f "$EAGERLY_INIT_DOTFILES" ]] && return 0
  _check_and_rebuild 0 &!
}


# ==============================================================================
# Startup
# ==============================================================================

if [[ -f "$STATIC_LOADER" && -f "$STATIC_LOADER_DEFER" ]]; then
  if [[ ! ( -f "$WATCHER_READY_FILE" && -O "$WATCHER_READY_FILE" ) && -f "$EAGERLY_INIT_DOTFILES" ]]; then
    _check_and_rebuild 1 || true
  fi
  source "$STATIC_LOADER"
else
  print -u2 -r -- "[dotfiles] Generating zsh-load cache..."
  if _rebuild_loader || _rebuild_loader --quarantine; then
    source "$STATIC_LOADER"
  else
    print -u2 -r -- "[dotfiles] Critical: failed to generate initial zsh cache."
  fi
fi
