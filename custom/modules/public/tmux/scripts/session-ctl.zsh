#!/usr/bin/env zsh
# ==============================================================================
# Tmux Session Lifecycle Controller
# ==============================================================================
#
# Single source of truth for primary / persisted / ephemeral tmux sessions:
#   - Primary session (`home` by default) persists for Chrome-like continuation.
#   - Secondary windows spawn collision-free lowercase CVCV ephemeral sessions.
#   - Closed panes, closed tabs/windows (with all their panes), and closed
#     ephemeral sessions survive in Purgatory for $TMUX_PURGATORY_TTL seconds
#     (default: 60s) and can be resurrected in LIFO order via `reopen`
#     (Ctrl+Shift+T), after which the singleton reaper kills them automatically.
#   - Launches and auto-builds the native C11 TUI (`../tui/.build/tmux-tui`)
#     for the Session Picker (`Ctrl+S`), Persist Session (`Ctrl+P`),
#     floating notification cards, and Purgatory reaper.
#
# Configurable environment variables (all optional):
#   TMUX_PRIMARY_SESSION       Primary persisted session name (default: home)
#   TMUX_PURGATORY_TTL         Seconds closed items survive in purgatory (default: 60)
#   TMUX_EPHEMERAL_GRACE_LIMIT Legacy fallback limit (default: 5)
#   TMUX_SESSION_BIN           Explicit tmux binary path (auto-detected if unset)
#   TMUX_HOMESCREEN            1/0 forces the homescreen on/off (default: ~/.tmux-homescreen flag)

() {
  emulate -L zsh
  setopt extended_glob pipe_fail

  zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null

  # --- Configuration ---

  local _TCTL_PRIMARY="${${TMUX_PRIMARY_SESSION:-home}:l}"
  local _TCTL_PURGATORY="__purgatory"
  local _TCTL_HOME_PREFIX="__home"
  local _TCTL_HOMESCREEN_FLAG="${TMUX_HOMESCREEN_FLAG:-$HOME/.tmux-homescreen}"
  local -i _TCTL_PURGATORY_TTL="${TMUX_PURGATORY_TTL:-60}"
  (( _TCTL_PURGATORY_TTL <= 0 )) && _TCTL_PURGATORY_TTL=60
  local -i _TCTL_GRACE_LIMIT="${TMUX_EPHEMERAL_GRACE_LIMIT:-5}"
  (( _TCTL_GRACE_LIMIT < 0 )) && _TCTL_GRACE_LIMIT=0

  local _TCTL_DIR="${${(%):-%x}:A:h}"
  local _TCTL_TUI_DIR="${_TCTL_DIR:h}/tui"
  local _TCTL_TUI_BIN="${_TCTL_TUI_DIR}/.build/tmux-tui"
  local _TCTL_TMUX=""
  local -a _TCTL_TMUX_ARGS=()
  [[ -n "${TMUX_SESSION_SOCKET-}" ]] && _TCTL_TMUX_ARGS=(-L "$TMUX_SESSION_SOCKET")

_tctl_resolve_tmux() {
  if [[ -n "${TMUX_SESSION_BIN-}" && -x "$TMUX_SESSION_BIN" && ! -d "$TMUX_SESSION_BIN" ]]; then
    _TCTL_TMUX="$TMUX_SESSION_BIN"
    return 0
  fi
  local candidate
  for candidate in \
    /opt/homebrew/bin/tmux \
    /usr/local/bin/tmux \
    /home/linuxbrew/.linuxbrew/bin/tmux \
    "$HOME/.local/bin/tmux" \
    /usr/bin/tmux; do
    if [[ -x "$candidate" && ! -d "$candidate" ]]; then
      _TCTL_TMUX="$candidate"
      return 0
    fi
  done
  if (( $+commands[tmux] )); then
    _TCTL_TMUX="$commands[tmux]"
    return 0
  fi
  return 1
}

# Ensures the native C11 TUI binary exists and is up to date with app sources.
_tctl_ensure_tui() {
  local need_build=0
  if [[ ! -x "$_TCTL_TUI_BIN" ]]; then
    need_build=1
  else
    local src
    for src in "$_TCTL_TUI_DIR"/**/*.{c,h}(N) "$_TCTL_TUI_DIR"/Makefile(N); do
      [[ "$src" == */tests/* || "$src" == */.build/* ]] && continue
      if [[ "$src" -nt "$_TCTL_TUI_BIN" ]]; then
        need_build=1
        break
      fi
    done
  fi

  (( ! need_build )) && return 0

  if ! (( $+commands[make] )) || ! (( $+commands[cc] )); then
    [[ -x "$_TCTL_TUI_BIN" ]] && return 0
    print -u2 -r -- "[tm] error: make and C compiler required to build $_TCTL_TUI_BIN"
    return 1
  fi

  local lock_dir="$_TCTL_TUI_DIR/.build.lock"
  local got_lock=0
  local -i wait_i=0
  while (( ++wait_i <= 40 )); do
    if mkdir "$lock_dir" 2>/dev/null; then
      got_lock=1
      break
    fi
    # Clear stale lock left by a crashed build (>60s old).
    if [[ -d "$lock_dir" ]]; then
      local -a stale=("$lock_dir"(N/ms+60))
      (( ${#stale} )) && rmdir "$lock_dir" 2>/dev/null
    fi
    sleep 0.05
  done

  # If another caller just finished compiling while we waited, skip rebuilding.
  if (( ! got_lock )); then
    [[ -x "$_TCTL_TUI_BIN" ]] && return 0
  fi

  local build_ok=0
  {
    local err_out=""
    if err_out="$(make -s -C "$_TCTL_TUI_DIR" build 2>&1)"; then
      build_ok=1
    elif [[ ! -x "$_TCTL_TUI_BIN" ]]; then
      print -u2 -r -- "[tm] error: failed to compile $_TCTL_TUI_BIN"
      [[ -n "$err_out" ]] && print -u2 -r -- "$err_out"
    fi
  } always {
    (( got_lock )) && rmdir "$lock_dir" 2>/dev/null
  }

  # Prefer an existing working binary over failing interactive keybinds.
  [[ -x "$_TCTL_TUI_BIN" ]] && return 0
  (( build_ok )) && [[ -x "$_TCTL_TUI_BIN" ]]
}

_tctl_now() {
  if [[ -n "${EPOCHSECONDS-}" ]]; then
    REPLY="$EPOCHSECONDS"
  else
    REPLY="$(date +%s 2>/dev/null || print -r -- 0)"
  fi
}

_tctl_valid_name() {
  local name="$1"
  [[ -n "$name" && ${#name} -le 64 && "$name" =~ '^[a-z0-9][a-z0-9_-]*$' ]]
}

_tctl_session_exists() {
  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" has-session -t "=$1" 2>/dev/null
}

# True when closing the final pane should land on the homescreen instead of closing the terminal.
_tctl_homescreen_enabled() {
  case "${TMUX_HOMESCREEN-}" in
    1|on|true|yes)  return 0 ;;
    0|off|false|no) return 1 ;;
  esac
  [[ -e "$_TCTL_HOMESCREEN_FLAG" ]]
}

_tctl_is_homescreen() {
  [[ "$1" == ${_TCTL_HOME_PREFIX}* ]]
}

# True when a purgatory window cannot go home: its origin is gone and the client is on the homescreen.
_tctl_needs_adoption() {
  local orig="$1" current="$2"
  _tctl_is_homescreen "$current" || return 1
  [[ -z "$orig" ]] || ! _tctl_session_exists "$orig"
}

# Moves a stashed purgatory window into a brand-new ephemeral session and switches the client there.
_tctl_adopt_window() {
  local wid="$1" client_tty="${2-}"
  _tctl_generate_cvcv
  local name="$REPLY" seed=""
  seed="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" new-session -d -s "$name" -P -F '#{window_id}' 2>/dev/null)" || return 1
  local -a c_flag=()
  [[ -n "$client_tty" ]] && c_flag=(-c "$client_tty")
  local opt
  local -a unset_opts=()
  for opt in kind session window_id split label panes closed_at expires_at seq; do
    unset_opts+=(set-option -wt "$wid" -u "@purgatory_${opt}" \;)
  done
  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
    set-option -t "=${name}:" @session_kind ephemeral \; \
    move-window -s "$wid" -t "=${name}:" \; \
    kill-window -t "$seed" \; \
    move-window -r -t "=${name}:" \; \
    "${unset_opts[@]}" \
    switch-client "${c_flag[@]}" -t "=${name}" 2>/dev/null || return 1
  REPLY="$name"
}

# Resolves the exact session currently attached to $1 (client_tty) via list-clients.
_tctl_client_session() {
  local want_tty="$1" ctty="" csess=""
  REPLY=""
  [[ -n "$want_tty" ]] || return 1
  while IFS=$'\t' read -r ctty csess; do
    if [[ "$ctty" == "$want_tty" && -n "$csess" ]]; then
      REPLY="$csess"
      return 0
    fi
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-clients -F $'#{client_tty}\t#{session_name}' 2>/dev/null)
  return 1
}

_tctl_session_kind() {
  local name="$1"
  if [[ "$name" == __* ]]; then
    REPLY="internal"
    return 0
  fi
  local kind=""
  kind="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" show-options -t "=$name:" -qv @session_kind 2>/dev/null)"
  if [[ -n "$kind" ]]; then
    REPLY="$kind"
  elif [[ "$name" == "$_TCTL_PRIMARY" ]]; then
    REPLY="primary"
  else
    REPLY="persisted"
  fi
}

_tctl_generate_cvcv() {
  local -a v=(a e i o u)
  local -a c=(b c d f g h j k l m n p q r s t v w x y z)
  local -A existing=()
  local s
  while IFS= read -r s; do
    [[ -n "$s" ]] && existing[$s]=1
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-sessions -F '#{session_name}' 2>/dev/null)

  local attempt=0 name=""
  while (( ++attempt <= 64 )); do
    name="${c[$(( RANDOM % 21 + 1 ))]}${v[$(( RANDOM % 5 + 1 ))]}${c[$(( RANDOM % 21 + 1 ))]}${v[$(( RANDOM % 5 + 1 ))]}"
    if [[ "$name" != "$_TCTL_PRIMARY" && -z "${existing[$name]-}" ]]; then
      REPLY="$name"
      return 0
    fi
  done

  REPLY="e${RANDOM}"
}

# Monotonic sequence number so rapid closes within the same second preserve strict LIFO.
_tctl_purgatory_next_seq() {
  local seq=""
  seq="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" show-options -gqv @purgatory_seq 2>/dev/null)"
  [[ "$seq" == <-> ]] || seq=0
  (( seq++ ))
  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -gq @purgatory_seq "$seq" 2>/dev/null
  REPLY="$seq"
}

# Ensures the singleton background C reaper is running (or wakes it via SIGUSR1).
_tctl_purgatory_wake() {
  _tctl_ensure_tui || return 0
  local -a cmd=("$_TCTL_TUI_BIN" "purgatory-reap" "--tmux" "$_TCTL_TMUX" "--ttl" "$_TCTL_PURGATORY_TTL")
  [[ -n "${TMUX_SESSION_SOCKET-}" ]] && cmd+=("--socket" "$TMUX_SESSION_SOCKET")
  "${cmd[@]}" >/dev/null 2>&1
  return 0
}

# Counts live unexpired items currently waiting in 60s Purgatory (panes + tabs + quit sessions).
_tctl_purgatory_count() {
  _tctl_now
  local -i now="$REPLY" count=0
  local wid="" exp="" closed=""
  while IFS=$'\x1f' read -r wid exp closed; do
    [[ -n "$wid" ]] || continue
    [[ "$exp" == <-> ]] || exp=0
    [[ "$closed" == <-> ]] || closed=0
    (( exp <= 0 && closed > 0 )) && exp=$(( closed + _TCTL_PURGATORY_TTL ))
    (( exp <= 0 || now < exp )) && (( ++count ))
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-windows -t "=${_TCTL_PURGATORY}" -F $'#{window_id}\x1f#{@purgatory_expires_at}\x1f#{@purgatory_closed_at}' 2>/dev/null)

  local name="" kind="" attached=""
  while IFS=$'\x1f' read -r name kind attached exp; do
    [[ -n "$name" && "$name" != "$_TCTL_PRIMARY" && "$kind" != "primary" ]] || continue
    (( ${attached:-0} == 0 )) || continue
    [[ "$exp" == <-> ]] || exp=0
    (( exp > 0 && now < exp )) && (( ++count ))
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-sessions -F $'#{session_name}\x1f#{@session_kind}\x1f#{session_attached}\x1f#{@purgatory_expires_at}' 2>/dev/null)

  REPLY="$count"
}

# Places a non-primary session into 60s Purgatory and wakes the singleton reaper.
# The primary session (`home`) is never placed into Purgatory or reaped.
_tctl_mark_session_purgatory() {
  local sess="$1"
  [[ -n "$sess" && "$sess" != "$_TCTL_PURGATORY" ]] || return 1
  local REPLY=""
  _tctl_session_kind "$sess"
  if [[ "$sess" == "$_TCTL_PRIMARY" || "$REPLY" == "primary" ]]; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
      set-option -t "=${sess}:" -u @purgatory_expires_at \; \
      set-option -t "=${sess}:" -u @purgatory_seq 2>/dev/null
    return 0
  fi
  _tctl_now
  local -i now="$REPLY"
  local -i exp=$(( now + _TCTL_PURGATORY_TTL ))
  _tctl_purgatory_next_seq
  local seq="$REPLY"
  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
    set-option -t "=${sess}:" @session_detached_at "$now" \; \
    set-option -t "=${sess}:" @purgatory_expires_at "$exp" \; \
    set-option -t "=${sess}:" @purgatory_seq "$seq" 2>/dev/null
  _tctl_purgatory_wake
}

# Builds a shell command invoking `session-ctl.zsh reopen` for clickable toast action buttons.
_tctl_reopen_action_cmd() {
  local current="${1-}" client_tty="${2-}"
  if [[ -n "${TMUX_SESSION_SOCKET-}" ]]; then
    REPLY="TMUX_SESSION_SOCKET=${(q)TMUX_SESSION_SOCKET} zsh -f ${(q)_TCTL_DIR}/session-ctl.zsh reopen ${(q)current} ${(q)client_tty}"
  else
    REPLY="zsh -f ${(q)_TCTL_DIR}/session-ctl.zsh reopen ${(q)current} ${(q)client_tty}"
  fi
}

# Moves an entire window (with all its panes & layout intact) into __purgatory.
_tctl_stash_window() {
  local sess="$1" win_id="$2" win_name="$3" panes="$4" client_tty="${5-}"
  local REPLY=""
  _tctl_now
  local -i now="$REPLY"
  local -i exp=$(( now + _TCTL_PURGATORY_TTL ))
  _tctl_purgatory_next_seq
  local seq="$REPLY"

  local created_init=0
  if ! _tctl_session_exists "$_TCTL_PURGATORY"; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" new-session -d -s "$_TCTL_PURGATORY" -n _init 'sleep 5' 2>/dev/null || return 1
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=${_TCTL_PURGATORY}:" @session_kind internal 2>/dev/null
    created_init=1
  fi

  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" move-window -d -s "$win_id" -t "=${_TCTL_PURGATORY}:" 2>/dev/null || {
    (( created_init )) && "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" kill-session -t "=${_TCTL_PURGATORY}" 2>/dev/null
    return 1
  }
  (( created_init )) && "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" kill-window -t "=${_TCTL_PURGATORY}:_init" 2>/dev/null

  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
    move-window -r -t "=${sess}:" \; \
    set-option -wt "$win_id" @purgatory_kind window \; \
    set-option -wt "$win_id" @purgatory_session "$sess" \; \
    set-option -wt "$win_id" @purgatory_label "${win_name:-tab}" \; \
    set-option -wt "$win_id" @purgatory_panes "${panes:-1}" \; \
    set-option -wt "$win_id" @purgatory_closed_at "$now" \; \
    set-option -wt "$win_id" @purgatory_expires_at "$exp" \; \
    set-option -wt "$win_id" @purgatory_seq "$seq" 2>/dev/null

  _tctl_purgatory_wake
  _tctl_purgatory_count
  local -i n_purg="$REPLY"

  local title="" body=""
  if (( ${panes:-1} > 1 )); then
    title="Closed tab (${panes} panes)"
  elif [[ -n "$win_name" ]]; then
    title="Closed tab · ${win_name}"
  else
    title="Tab sent to purgatory"
  fi
  if (( n_purg > 1 )); then
    body="${n_purg} in purgatory · expires in ${_TCTL_PURGATORY_TTL}s"
  else
    body="Held in purgatory for ${_TCTL_PURGATORY_TTL}s"
  fi

  _tctl_reopen_action_cmd "$sess" "$client_tty"
  local act_cmd="$REPLY"
  local -a nflags=()
  [[ -n "$sess" ]] && nflags+=(--current "$sess")
  [[ -n "$client_tty" ]] && nflags+=(--client "$client_tty")
  _cmd_notify --level info --icon "󰊠" \
              --title "$title" --body "$body" \
              --action-key "󰕌" --action-label "Resurrect" \
              --action-hint "or Ctrl+Shift+T" --action-cmd "$act_cmd" \
              --duration 3500 "${nflags[@]}"
  return 0
}

# Lists detached grace-pool ephemeral sessions (NO 60s purgatory expiry) newest-first.
_tctl_detached_grace_ephemerals() {
  local name kind attached exp detached_at seq activity ts
  local -a rows=()

  while IFS=$'\x1f' read -r name kind attached exp detached_at seq activity; do
    [[ -n "$name" && "$kind" == "ephemeral" ]] || continue
    (( ${attached:-0} == 0 )) || continue
    [[ "$exp" == <-> ]] || exp=0
    (( exp > 0 )) && continue
    ts="${detached_at:-${activity:-0}}"
    [[ "$ts" == <-> ]] || ts=0
    [[ "$seq" == <-> ]] || seq=0
    rows+=("$(printf '%012d\x1f%09d\x1f%s' "$ts" "$seq" "$name")")
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-sessions -F $'#{session_name}\x1f#{@session_kind}\x1f#{session_attached}\x1f#{@purgatory_expires_at}\x1f#{@session_detached_at}\x1f#{@purgatory_seq}\x1f#{session_activity}' 2>/dev/null)

  (( ${#rows} )) || return 0
  print -l -r -- "${(On)rows[@]}"
}

# Returns 0 if $1 is a fresh, single-pane idle ephemeral session safe to discard.
_tctl_is_empty_ephemeral() {
  local name="$1"
  local REPLY=""
  _tctl_session_kind "$name"
  [[ "$REPLY" == "ephemeral" ]] || return 1

  local meta="" wins="" attached=""
  meta="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "=$name:" -p $'#{session_windows}\t#{session_attached}' 2>/dev/null)" || return 1
  IFS=$'\t' read -r wins attached <<< "$meta"
  (( ${wins:-0} == 1 && ${attached:-0} <= 1 )) || return 1

  local pane_meta="" panes="" cmd=""
  pane_meta="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-panes -t "=$name:" -F $'#{window_panes}\t#{pane_current_command}' 2>/dev/null | head -n 1)" || return 1
  IFS=$'\t' read -r panes cmd <<< "$pane_meta"
  (( ${panes:-0} == 1 )) || return 1

  case "${cmd#-}" in
    zsh|bash|fish|sh|nu) return 0 ;;
    *) return 1 ;;
  esac
}


# ==============================================================================
# Commands
# ==============================================================================

# Reaps expired 60s Purgatory items AND enforces the 5-slot LRU grace cap on
# Cmd+W-detached ephemeral sessions (or clears both pools with --all).
_cmd_reap() {
  local reap_all=0
  [[ "${1-}" == "--all" || "${1-}" == "-a" ]] && reap_all=1

  local REPLY=""
  _tctl_now
  local -i now="$REPLY" killed=0

  # 1. Reap expired __purgatory windows (panes & tabs)
  local wid="" exp="" closed=""
  while IFS=$'\x1f' read -r wid exp closed; do
    [[ -n "$wid" ]] || continue
    [[ "$exp" == <-> ]] || exp=0
    [[ "$closed" == <-> ]] || closed=0
    (( exp <= 0 && closed > 0 )) && exp=$(( closed + _TCTL_PURGATORY_TTL ))
    if (( reap_all || (exp > 0 && now >= exp) )); then
      if "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" kill-window -t "$wid" 2>/dev/null; then
        (( ++killed ))
      fi
    fi
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-windows -t "=${_TCTL_PURGATORY}" -F $'#{window_id}\x1f#{@purgatory_expires_at}\x1f#{@purgatory_closed_at}' 2>/dev/null)

  # 2. Reap expired detached non-primary sessions explicitly placed in 60s Purgatory
  local name="" skind="" attached=""
  while IFS=$'\x1f' read -r name skind attached exp; do
    [[ -n "$name" && "$name" != "$_TCTL_PURGATORY" && "$name" != "$_TCTL_PRIMARY" && "$skind" != "primary" ]] || continue
    (( ${attached:-0} == 0 )) || continue
    [[ "$exp" == <-> ]] || exp=0
    (( exp > 0 )) || continue
    if (( reap_all || now >= exp )); then
      if "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" kill-session -t "=$name" 2>/dev/null; then
        (( ++killed ))
      fi
    fi
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-sessions -F $'#{session_name}\x1f#{@session_kind}\x1f#{session_attached}\x1f#{@purgatory_expires_at}' 2>/dev/null)

  # 3. Enforce strict LRU-N cap on Cmd+W-detached ephemeral sessions in the grace pool
  local -a grace=()
  local line=""
  while IFS= read -r line; do
    [[ -n "$line" ]] && grace+=("$line")
  done < <(_tctl_detached_grace_ephemerals)

  local -i limit=$_TCTL_GRACE_LIMIT idx=0
  (( reap_all )) && limit=0
  for line in "${grace[@]}"; do
    (( ++idx ))
    if (( idx > limit )); then
      name="${line##*$'\x1f'}"
      if "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" kill-session -t "=$name" 2>/dev/null; then
        (( ++killed ))
      fi
    fi
  done

  (( reap_all )) && print -r -- "$killed"
  return 0
}

# Ensures default metadata when a session is created outside session-ctl.
_cmd_on_create() {
  local name="${1-}"
  [[ -n "$name" ]] || return 0
  local existing=""
  existing="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" show-options -t "=$name:" -qv @session_kind 2>/dev/null)"
  [[ -n "$existing" ]] && return 0

  if [[ "$name" == "$_TCTL_PURGATORY" ]]; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$name:" @session_kind internal 2>/dev/null
  elif [[ "$name" == "$_TCTL_PRIMARY" ]]; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$name:" @session_kind primary 2>/dev/null
  else
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$name:" @session_kind persisted 2>/dev/null
  fi
}

# Cmd+W / Ctrl+D detach handler:
# - Preserves @purgatory_expires_at if the session was explicitly sent to 60s Purgatory (Ctrl+W/Ctrl+Q).
# - Otherwise places detached ephemeral sessions into the 5-slot LRU grace pool (no 60s death).
_cmd_on_detach() {
  local name="${1-}"
  local REPLY=""
  _tctl_now
  local -i now="$REPLY"

  if [[ -n "$name" && "$name" != "$_TCTL_PURGATORY" ]] && _tctl_session_exists "$name"; then
    local attached=""
    attached="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "=$name:" -p '#{session_attached}' 2>/dev/null)"
    if (( ${attached:-0} == 0 )); then
      local existing_exp=""
      existing_exp="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" show-options -t "=$name:" -qv @purgatory_expires_at 2>/dev/null)"
      if [[ "$existing_exp" == <-> ]] && (( existing_exp > 0 )); then
        _tctl_purgatory_wake
      else
        _tctl_session_kind "$name"
        if [[ "$REPLY" == "ephemeral" ]]; then
          "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$name:" @session_detached_at "$now" 2>/dev/null
        fi
      fi
    fi
  fi

  _cmd_reap
}

# Smart Ctrl+W: pane -> purgatory | tab -> purgatory | last tab -> detach (ephemeral -> purgatory).
_cmd_close() {
  local sess="${1-}" win_id="${2-}" pane_id="${3-}" client_tty="${4-}"

  # Resolve the client's live active session via list-clients (display-message -c alone
  # does NOT set the target pane/session for format expansion!).
  local REPLY="" target=""
  if [[ -n "$client_tty" ]] && _tctl_client_session "$client_tty"; then
    target="=${REPLY}:"
  elif [[ -n "$pane_id" ]]; then
    target="$pane_id"
  elif [[ -n "$win_id" ]]; then
    target="$win_id"
  elif [[ -n "$sess" ]]; then
    target="=${sess}:"
  fi

  local meta=""
  if [[ -n "$target" ]]; then
    meta="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "$target" -p $'#{session_name}\t#{window_id}\t#{pane_id}\t#{window_panes}\t#{session_windows}\t#{pane_width}\t#{window_width}\t#{pane_current_command}\t#{window_name}' 2>/dev/null)"
  else
    meta="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p $'#{session_name}\t#{window_id}\t#{pane_id}\t#{window_panes}\t#{session_windows}\t#{pane_width}\t#{window_width}\t#{pane_current_command}\t#{window_name}' 2>/dev/null)"
  fi

  local panes="" wins="" pane_w="" win_w="" cmd="" win_name=""
  IFS=$'\t' read -r sess win_id pane_id panes wins pane_w win_w cmd win_name <<< "$meta"
  [[ -n "$sess" && -n "$win_id" && -n "$pane_id" && "$sess" != "$_TCTL_PURGATORY" ]] || return 0
  if _tctl_is_homescreen "$sess"; then
    _cmd_quit_session "$sess" "$client_tty"
    return 0
  fi

  # 1. Multiple panes in tab -> send active pane to purgatory via break-pane
  if (( ${panes:-1} > 1 )); then
    local split_hint="v"
    (( ${pane_w:-0} < ${win_w:-0} )) && split_hint="h"

    local REPLY=""
    _tctl_now
    local -i now="$REPLY"
    local -i exp=$(( now + _TCTL_PURGATORY_TTL ))
    _tctl_purgatory_next_seq
    local seq="$REPLY"

    local created_init=0
    if ! _tctl_session_exists "$_TCTL_PURGATORY"; then
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" new-session -d -s "$_TCTL_PURGATORY" -n _init 'sleep 5' 2>/dev/null || return 0
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=${_TCTL_PURGATORY}:" @session_kind internal 2>/dev/null
      created_init=1
    fi

    local purg_wid=""
    purg_wid="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" break-pane -d -P -F '#{window_id}' -s "$pane_id" -t "=${_TCTL_PURGATORY}:" 2>/dev/null)"
    (( created_init )) && "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" kill-window -t "=${_TCTL_PURGATORY}:_init" 2>/dev/null
    [[ -n "$purg_wid" ]] || return 0

    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
      set-option -wt "$purg_wid" @purgatory_kind pane \; \
      set-option -wt "$purg_wid" @purgatory_session "$sess" \; \
      set-option -wt "$purg_wid" @purgatory_window_id "$win_id" \; \
      set-option -wt "$purg_wid" @purgatory_split "$split_hint" \; \
      set-option -wt "$purg_wid" @purgatory_label "${cmd:-pane}" \; \
      set-option -wt "$purg_wid" @purgatory_panes 1 \; \
      set-option -wt "$purg_wid" @purgatory_closed_at "$now" \; \
      set-option -wt "$purg_wid" @purgatory_expires_at "$exp" \; \
      set-option -wt "$purg_wid" @purgatory_seq "$seq" 2>/dev/null

    _tctl_purgatory_wake
    _tctl_purgatory_count
    local -i n_purg="$REPLY"

    local title="Closed pane"
    [[ -n "$cmd" ]] && title="Closed pane · ${cmd}"
    local body="Held in purgatory for ${_TCTL_PURGATORY_TTL}s"
    (( n_purg > 1 )) && body="${n_purg} in purgatory · expires in ${_TCTL_PURGATORY_TTL}s"

    _tctl_reopen_action_cmd "$sess" "$client_tty"
    local act_cmd="$REPLY"
    local -a nflags=(--current "$sess")
    [[ -n "$client_tty" ]] && nflags+=(--client "$client_tty")
    _cmd_notify --level info --icon "󰊠" \
                --title "$title" --body "$body" \
                --action-key "󰕌" --action-label "Resurrect" \
                --action-hint "or Ctrl+Shift+T" --action-cmd "$act_cmd" \
                --duration 3500 "${nflags[@]}"
    return 0
  fi

  # 2. Single pane, multiple tabs -> send entire tab to purgatory via move-window
  if (( ${wins:-1} > 1 )); then
    _tctl_stash_window "$sess" "$win_id" "$win_name" "$panes" "$client_tty"
    return 0
  fi

  # 3. Last pane of last tab -> send entire session into 60s Purgatory, then land on the
  #    homescreen (when enabled) or detach (use Ctrl+D or Cmd+W to detach without killing).
  _tctl_mark_session_purgatory "$sess"
  _tctl_leave_session "$sess" "$client_tty"
  return 0
}

# Moves the client off a session that has just been closed: homescreen if enabled, else detach.
_tctl_leave_session() {
  local sess="$1" client_tty="${2-}"
  _tctl_dismiss_notify "$client_tty"
  if [[ -n "$client_tty" ]] && _tctl_homescreen_enabled && _cmd_homescreen "$sess" "$client_tty"; then
    return 0
  fi
  if [[ -n "$client_tty" ]]; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" detach-client -t "$client_tty" 2>/dev/null
  else
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" detach-client -s "=${sess}" 2>/dev/null
  fi
  return 0
}

# Closes an entire window (including all its panes) into purgatory (Prefix+&).
_cmd_close_window() {
  local sess="${1-}" win_id="${2-}" client_tty="${3-}"
  local REPLY="" target=""
  if [[ -n "$client_tty" ]] && _tctl_client_session "$client_tty"; then
    target="=${REPLY}:"
  elif [[ -n "$win_id" ]]; then
    target="$win_id"
  elif [[ -n "$sess" ]]; then
    target="=${sess}:"
  fi
  local meta=""
  if [[ -n "$target" ]]; then
    meta="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "$target" -p $'#{session_name}\t#{window_id}\t#{window_panes}\t#{session_windows}\t#{window_name}' 2>/dev/null)"
  else
    meta="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p $'#{session_name}\t#{window_id}\t#{window_panes}\t#{session_windows}\t#{window_name}' 2>/dev/null)"
  fi
  local panes="" wins="" win_name=""
  IFS=$'\t' read -r sess win_id panes wins win_name <<< "$meta"
  [[ -n "$sess" && -n "$win_id" && "$sess" != "$_TCTL_PURGATORY" ]] || return 0
  if _tctl_is_homescreen "$sess"; then
    _cmd_quit_session "$sess" "$client_tty"
    return 0
  fi

  if (( ${wins:-1} > 1 )); then
    _tctl_stash_window "$sess" "$win_id" "$win_name" "$panes" "$client_tty"
    return 0
  fi

  _tctl_mark_session_purgatory "$sess"
  _tctl_leave_session "$sess" "$client_tty"
  return 0
}

# Global Ctrl+D: detaches from the current session without killing it or putting it
# in Purgatory. Lands on the homescreen when enabled, or detaches the client.
# Pressing Ctrl+D while already on the homescreen detaches/closes the window.
_cmd_detach() {
  local sess="${1-}" client_tty="${2-}"
  local REPLY=""
  if [[ -n "$client_tty" ]] && _tctl_client_session "$client_tty"; then
    sess="$REPLY"
  elif [[ -z "$sess" ]]; then
    sess="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p '#{session_name}' 2>/dev/null)"
  fi
  if [[ -z "$client_tty" ]]; then
    client_tty="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p '#{client_tty}' 2>/dev/null)"
  fi
  [[ -n "$sess" && "$sess" != "$_TCTL_PURGATORY" ]] || return 0

  if _tctl_is_homescreen "$sess"; then
    _cmd_quit_session "$sess" "$client_tty"
    return 0
  fi

  if [[ -n "$client_tty" ]] && _tctl_homescreen_enabled && _cmd_homescreen "$sess" "$client_tty"; then
    _cmd_on_detach "$sess"
    return 0
  fi

  if [[ -n "$client_tty" ]]; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" detach-client -t "$client_tty" 2>/dev/null
  else
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" detach-client -s "=${sess}" 2>/dev/null
  fi
  return 0
}

# Global Ctrl+Q: immediately kills the entire current session (bypassing Purgatory).
_cmd_quit_session() {
  local sess="${1-}" client_tty="${2-}"
  local REPLY=""
  if [[ -n "$client_tty" ]] && _tctl_client_session "$client_tty"; then
    sess="$REPLY"
  elif [[ -z "$sess" ]]; then
    sess="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p '#{session_name}' 2>/dev/null)"
  fi
  [[ -n "$sess" && "$sess" != "$_TCTL_PURGATORY" ]] || return 0

  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" kill-session -t "=${sess}" 2>/dev/null
  return 0
}

# Launches or attaches to the primary session (if unattached), otherwise creates
# a new ephemeral session so multiple terminal windows never mirror each other.
_cmd_launch() {
  local use_exec=0
  [[ "${1-}" == "--exec" ]] && use_exec=1

  local -a extra_bins=()
  (( ${path[(Ie)${_TCTL_TMUX:h}]} )) || extra_bins+=("${_TCTL_TMUX:h}")
  [[ -d /opt/homebrew/bin ]] && extra_bins+=(/opt/homebrew/bin /opt/homebrew/sbin)
  [[ -d /home/linuxbrew/.linuxbrew/bin ]] && extra_bins+=(/home/linuxbrew/.linuxbrew/bin /home/linuxbrew/.linuxbrew/sbin)
  [[ -d "$HOME/.cargo/bin" ]] && extra_bins+=("$HOME/.cargo/bin")
  typeset -gU path
  (( ${#extra_bins} )) && path=("${extra_bins[@]}" "${path[@]}")
  export EDITOR="${EDITOR:-nvim}"

  _cmd_reap

  local target=""
  if ! _tctl_session_exists "$_TCTL_PRIMARY"; then
    target="$_TCTL_PRIMARY"
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" new-session -d -s "$target" || return 1
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$target:" @session_kind primary 2>/dev/null
  else
    local attached=""
    attached="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "=$_TCTL_PRIMARY:" -p '#{session_attached}' 2>/dev/null)"
    if (( ${attached:-0} == 0 )); then
      target="$_TCTL_PRIMARY"
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$target:" @session_kind primary 2>/dev/null
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$target:" -u @session_detached_at 2>/dev/null
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$target:" -u @purgatory_expires_at 2>/dev/null
    else
      local REPLY=""
      _tctl_generate_cvcv
      target="$REPLY"
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" new-session -d -s "$target" || return 1
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$target:" @session_kind ephemeral 2>/dev/null
    fi
  fi

  if (( use_exec )); then
    exec "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" attach-session -t "=$target"
  else
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" attach-session -t "=$target"
  fi
}

# Resurrects the most recently closed pane, tab (with all panes), or ephemeral session
# from Purgatory in strict LIFO order (Chrome Ctrl+Shift+T).
_cmd_reopen() {
  local current="${1-}"
  local client_tty="${2-}"
  local active_wid="${3-}"

  _cmd_reap

  local -a c_flag=() t_flag=()
  if [[ -n "$client_tty" ]]; then
    c_flag=(-c "$client_tty")
    t_flag=(-t "$client_tty")
  fi

  if [[ -z "$current" ]]; then
    local REPLY=""
    if [[ -n "$client_tty" ]] && _tctl_client_session "$client_tty"; then
      current="$REPLY"
    elif [[ -n "${TMUX-}" ]]; then
      current="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p '#{session_name}' 2>/dev/null)"
    fi
  fi
  if [[ -z "$active_wid" && -n "$current" ]]; then
    active_wid="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "=${current}:" -p '#{window_id}' 2>/dev/null)"
  fi

  # Collect all candidates:
  #   tier 2 (priority): 60s Purgatory items (__purgatory panes/tabs + sessions with @purgatory_expires_at > 0)
  #   tier 1 (fallback): 5-slot LRU grace-pool ephemeral sessions (Cmd+W / Ctrl+D)
  local -a candidates=()
  local wid="" pkind="" psess="" pwid="" psplit="" plabel="" ppanes="" pclosed="" pseq=""
  while IFS=$'\x1f' read -r wid pkind psess pwid psplit plabel ppanes pclosed pseq; do
    [[ -n "$wid" ]] || continue
    [[ "$pclosed" == <-> ]] || pclosed=0
    [[ "$pseq" == <-> ]] || pseq=0
    [[ -n "$pkind" ]] || pkind="window"
    candidates+=("$(printf '2\x1f%012d\x1f%09d\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s' \
      "$pclosed" "$pseq" "$pkind" "$wid" "$psess" "$pwid" "$psplit" "$plabel" "${ppanes:-1}")")
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-windows -t "=${_TCTL_PURGATORY}" \
    -F $'#{window_id}\x1f#{@purgatory_kind}\x1f#{@purgatory_session}\x1f#{@purgatory_window_id}\x1f#{@purgatory_split}\x1f#{@purgatory_label}\x1f#{@purgatory_panes}\x1f#{@purgatory_closed_at}\x1f#{@purgatory_seq}' 2>/dev/null)

  local sname="" satt="" sexp="" sdet="" sseq="" swins=""
  while IFS=$'\x1f' read -r sname satt sexp sdet sseq swins; do
    [[ -n "$sname" && "$sname" != "$current" && "$sname" != "$_TCTL_PURGATORY" ]] || continue
    (( ${satt:-0} == 0 )) || continue
    [[ "$sexp" == <-> ]] || sexp=0
    (( sexp > 0 )) || continue
    [[ "$sdet" == <-> ]] || sdet=0
    [[ "$sseq" == <-> ]] || sseq=0
    candidates+=("$(printf '2\x1f%012d\x1f%09d\x1fsession\x1f%s\x1f%s\x1f\x1f\x1f%s\x1f%s' \
      "$sdet" "$sseq" "$sname" "$sname" "$sname" "${swins:-1}")")
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-sessions \
    -F $'#{session_name}\x1f#{session_attached}\x1f#{@purgatory_expires_at}\x1f#{@session_detached_at}\x1f#{@purgatory_seq}\x1f#{session_windows}' 2>/dev/null)

  local ts=""
  while IFS=$'\x1f' read -r ts sseq sname; do
    [[ -n "$sname" && "$sname" != "$current" ]] || continue
    if _tctl_session_exists "$sname"; then
      candidates+=("$(printf '1\x1f%012d\x1f%09d\x1fgrace\x1f%s\x1f%s\x1f\x1f\x1f%s\x1f1' "$ts" "$sseq" "$sname" "$sname" "$sname")")
    fi
  done < <(_tctl_detached_grace_ephemerals)

  if (( ${#candidates} == 0 )); then
    if [[ -n "${TMUX-}" || -n "$client_tty" ]]; then
      local pick_act=""
      if [[ -n "${TMUX_SESSION_SOCKET-}" ]]; then
        pick_act="TMUX_SESSION_SOCKET=${(q)TMUX_SESSION_SOCKET} zsh -f ${(q)_TCTL_DIR}/session-ctl.zsh pick-popup ${(q)current} ${(q)client_tty}"
      else
        pick_act="zsh -f ${(q)_TCTL_DIR}/session-ctl.zsh pick-popup ${(q)current} ${(q)client_tty}"
      fi
      local -a nflags=()
      [[ -n "$current" ]] && nflags+=(--current "$current")
      [[ -n "$client_tty" ]] && nflags+=(--client "$client_tty")
      _cmd_notify --level info --icon "󰊠" \
                  --title "Purgatory is empty" \
                  --body "Nothing left to resurrect" \
                  --action-key "" --action-label "Sessions" \
                  --action-hint "or Ctrl+S" --action-cmd "$pick_act" \
                  "${nflags[@]}"
      return 0
    else
      print -u2 -r -- "[tm] purgatory is empty — nothing to resurrect."
      return 1
    fi
  fi

  # Pick the newest item (strict LIFO by closed_at, then seq)
  local -a sorted=("${(On)candidates[@]}")
  local top="${sorted[1]}"
  local _tier="" _ts="" _seq="" kind="" item_id="" orig_sess="" orig_wid="" split_hint="" label="" panes=""
  IFS=$'\x1f' read -r _tier _ts _seq kind item_id orig_sess orig_wid split_hint label panes <<< "$top"

  local REPLY=""
  local notify_title="" notify_body="" notify_sess="$current"

  if [[ "$kind" == (pane|window) ]] && _tctl_needs_adoption "$orig_sess" "$current"; then
    _tctl_adopt_window "$item_id" "$client_tty" || return 0
    notify_sess="$REPLY"
    notify_title="Resurrected ${label:-$kind} in ${REPLY}"

  elif [[ "$kind" == "pane" ]]; then
    local target_sess="$current"
    if [[ -n "$orig_sess" && "$orig_sess" != "$current" ]] && _tctl_session_exists "$orig_sess"; then
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" switch-client "${c_flag[@]}" -t "=$orig_sess" 2>/dev/null
      target_sess="$orig_sess"
    fi
    notify_sess="$target_sess"

    # Prefer original window if it still exists in target_sess; else join into active window
    local target_win="$active_wid"
    if [[ -n "$orig_wid" ]]; then
      local win_sess=""
      win_sess="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "$orig_wid" -p '#{session_name}' 2>/dev/null)"
      if [[ "$win_sess" == "$target_sess" ]]; then
        target_win="$orig_wid"
        "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" select-window -t "$target_win" 2>/dev/null
      fi
    fi
    [[ -n "$target_win" ]] || target_win="=${target_sess}:"

    local jflag="-h"
    [[ "$split_hint" == "v" ]] && jflag="-v"
    if ! "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" join-pane "$jflag" -s "$item_id" -t "$target_win" 2>/dev/null; then
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" join-pane -s "$item_id" -t "$target_win" 2>/dev/null || \
        "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" move-window -s "$item_id" -t "=${target_sess}:" 2>/dev/null
    fi
    notify_title="Resurrected pane"
    [[ -n "$label" ]] && notify_title="Resurrected pane · ${label}"

  elif [[ "$kind" == "window" ]]; then
    local target_sess="$current"
    if [[ -n "$orig_sess" && "$orig_sess" != "$current" ]] && _tctl_session_exists "$orig_sess"; then
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" switch-client "${c_flag[@]}" -t "=$orig_sess" 2>/dev/null
      target_sess="$orig_sess"
    fi
    notify_sess="$target_sess"

    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
      move-window -s "$item_id" -t "=${target_sess}:" \; \
      select-window -t "$item_id" \; \
      set-option -wt "$item_id" -u @purgatory_kind \; \
      set-option -wt "$item_id" -u @purgatory_session \; \
      set-option -wt "$item_id" -u @purgatory_window_id \; \
      set-option -wt "$item_id" -u @purgatory_split \; \
      set-option -wt "$item_id" -u @purgatory_label \; \
      set-option -wt "$item_id" -u @purgatory_panes \; \
      set-option -wt "$item_id" -u @purgatory_closed_at \; \
      set-option -wt "$item_id" -u @purgatory_expires_at \; \
      set-option -wt "$item_id" -u @purgatory_seq 2>/dev/null

    if (( ${panes:-1} > 1 )); then
      notify_title="Resurrected tab (${panes} panes)"
    elif [[ -n "$label" ]]; then
      notify_title="Resurrected tab · ${label}"
    else
      notify_title="Resurrected tab"
    fi

  else
    # Ephemeral session resurrection
    local target="$item_id"
    local discard_current=0
    if [[ -n "$current" ]] && _tctl_is_empty_ephemeral "$current"; then
      discard_current=1
    fi
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
      set-option -t "=$target:" -u @session_detached_at \; \
      set-option -t "=$target:" -u @purgatory_expires_at \; \
      set-option -t "=$target:" -u @purgatory_seq 2>/dev/null

    if [[ -n "${TMUX-}" || -n "$client_tty" ]]; then
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" switch-client "${c_flag[@]}" -t "=$target" || return 0
      if (( discard_current )); then
        "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" kill-session -t "=$current" 2>/dev/null
      fi
      notify_sess="$target"
      if [[ "$kind" == "grace" ]]; then
        notify_title="Reopened ${target}"
      else
        notify_title="Resurrected ${target}"
      fi
    else
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" attach-session -t "=$target"
      return $?
    fi
  fi

  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" refresh-client "${t_flag[@]}" -S 2>/dev/null
  _tctl_purgatory_count
  local -i rem="$REPLY"
  if [[ "$kind" == "grace" ]]; then
    notify_body="Restored from ${_TCTL_GRACE_LIMIT}-slot grace pool"
  elif (( rem > 0 )); then
    notify_body="${rem} remaining in purgatory"
  else
    notify_body="Purgatory is now empty"
  fi

  if [[ -n "${TMUX-}" || -n "$client_tty" ]]; then
    local -a nflags=()
    [[ -n "$notify_sess" ]] && nflags+=(--current "$notify_sess")
    [[ -n "$client_tty" ]] && nflags+=(--client "$client_tty")
    if (( rem > 0 )) && [[ "$kind" != "grace" ]]; then
      _tctl_reopen_action_cmd "$notify_sess" "$client_tty"
      local act_cmd="$REPLY"
      _cmd_notify --level success --icon "󰊠" \
                  --title "$notify_title" --body "$notify_body" \
                  --action-key "󰕌" --action-label "Resurrect" \
                  --action-hint "or Ctrl+Shift+T" --action-cmd "$act_cmd" \
                  --duration 3000 "${nflags[@]}"
    else
      _cmd_notify --level success --icon "󰊠" \
                  --title "$notify_title" --body "$notify_body" \
                  --duration 2600 "${nflags[@]}"
    fi
  fi
  return 0
}

# Resurrects a specific stashed pane or tab from __purgatory by window_id (used by Ctrl+S picker).
_cmd_reopen_id() {
  local wid="$1" current="${2-}" client_tty="${3-}"
  [[ -n "$wid" ]] || return 1

  local -a c_flag=() t_flag=()
  if [[ -n "$client_tty" ]]; then
    c_flag=(-c "$client_tty")
    t_flag=(-t "$client_tty")
  fi

  local REPLY=""
  if [[ -z "$current" && -n "$client_tty" ]] && _tctl_client_session "$client_tty"; then
    current="$REPLY"
  fi

  local meta=""
  meta="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "$wid" \
    -p $'#{@purgatory_kind}\x1f#{@purgatory_session}\x1f#{@purgatory_window_id}\x1f#{@purgatory_split}\x1f#{@purgatory_label}\x1f#{@purgatory_panes}' 2>/dev/null)" || return 1

  local kind="" orig_sess="" orig_wid="" split_hint="" label="" panes=""
  IFS=$'\x1f' read -r kind orig_sess orig_wid split_hint label panes <<< "$meta"
  [[ -n "$kind" ]] || kind="window"

  if _tctl_needs_adoption "$orig_sess" "$current"; then
    _tctl_adopt_window "$wid" "$client_tty"
    return 0
  fi

  local target_sess="$current"
  if [[ -n "$orig_sess" && "$orig_sess" != "$current" ]] && _tctl_session_exists "$orig_sess"; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" switch-client "${c_flag[@]}" -t "=$orig_sess" 2>/dev/null
    target_sess="$orig_sess"
  fi
  [[ -n "$target_sess" ]] || target_sess="$_TCTL_PRIMARY"

  if [[ "$kind" == "pane" ]]; then
    local target_win=""
    if [[ -n "$orig_wid" ]]; then
      local win_sess=""
      win_sess="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "$orig_wid" -p '#{session_name}' 2>/dev/null)"
      if [[ "$win_sess" == "$target_sess" ]]; then
        target_win="$orig_wid"
        "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" select-window -t "$target_win" 2>/dev/null
      fi
    fi
    [[ -n "$target_win" ]] || target_win="=${target_sess}:"
    local jflag="-h"
    [[ "$split_hint" == "v" ]] && jflag="-v"
    if ! "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" join-pane "$jflag" -s "$wid" -t "$target_win" 2>/dev/null; then
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" join-pane -s "$wid" -t "$target_win" 2>/dev/null || \
        "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" move-window -s "$wid" -t "=${target_sess}:" 2>/dev/null
    fi
  else
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
      move-window -s "$wid" -t "=${target_sess}:" \; \
      select-window -t "$wid" \; \
      set-option -wt "$wid" -u @purgatory_kind \; \
      set-option -wt "$wid" -u @purgatory_session \; \
      set-option -wt "$wid" -u @purgatory_window_id \; \
      set-option -wt "$wid" -u @purgatory_split \; \
      set-option -wt "$wid" -u @purgatory_label \; \
      set-option -wt "$wid" -u @purgatory_panes \; \
      set-option -wt "$wid" -u @purgatory_closed_at \; \
      set-option -wt "$wid" -u @purgatory_expires_at \; \
      set-option -wt "$wid" -u @purgatory_seq 2>/dev/null
  fi

  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" refresh-client "${t_flag[@]}" -S 2>/dev/null
  return 0
}

# Prints a human-readable summary of everything currently in Purgatory (`tm purgatory`).
_cmd_purgatory_list() {
  _cmd_reap
  local REPLY=""
  _tctl_now
  local -i now="$REPLY" found=0

  local wid="" pkind="" psess="" plabel="" ppanes="" pexp=""
  while IFS=$'\x1f' read -r wid pkind psess plabel ppanes pexp; do
    [[ -n "$wid" ]] || continue
    [[ "$pexp" == <-> ]] || pexp=$(( now + _TCTL_PURGATORY_TTL ))
    local -i rem=$(( pexp - now ))
    (( rem < 0 )) && rem=0
    local detail="$plabel"
    (( ${ppanes:-1} > 1 )) && detail="${plabel} (${ppanes} panes)"
    printf '  %-7s  %-24s  from %-12s  %2ds left\n' "${pkind:-window}" "$detail" "${psess:-?}" "$rem"
    (( ++found ))
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-windows -t "=${_TCTL_PURGATORY}" \
    -F $'#{window_id}\x1f#{@purgatory_kind}\x1f#{@purgatory_session}\x1f#{@purgatory_label}\x1f#{@purgatory_panes}\x1f#{@purgatory_expires_at}' 2>/dev/null)

  local name="" attached="" exp="" wins=""
  while IFS=$'\x1f' read -r name attached exp wins; do
    [[ -n "$name" && "$name" != "$_TCTL_PURGATORY" ]] || continue
    (( ${attached:-0} == 0 )) || continue
    [[ "$exp" == <-> ]] || exp=0
    (( exp > 0 )) || continue
    local -i rem=$(( exp - now ))
    (( rem < 0 )) && rem=0
    printf '  %-7s  %-24s  %-17s  %2ds left\n' "session" "$name" "${wins:-1} tab(s)" "$rem"
    (( ++found ))
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-sessions \
    -F $'#{session_name}\x1f#{session_attached}\x1f#{@purgatory_expires_at}\x1f#{session_windows}' 2>/dev/null)

  (( found == 0 )) && print -r -- "[tm] purgatory is empty."
  return 0
}

# Promotes an ephemeral session (or renames a persisted session) to persisted.
_cmd_persist() {
  local current="${1-}"
  local raw_name="${2-}"
  local new_name="${raw_name:l}"
  new_name="${new_name// /-}"

  [[ -n "$current" ]] || { print -u2 -r -- "[tm] error: no target session specified."; return 1; }
  _tctl_session_exists "$current" || { print -u2 -r -- "[tm] error: session '$current' not found."; return 1; }

  local REPLY=""
  _tctl_session_kind "$current"
  if [[ "$REPLY" == "primary" ]]; then
    print -u2 -r -- "[tm] '$current' is already your primary persisted session."
    return 1
  fi

  if ! _tctl_valid_name "$new_name"; then
    print -u2 -r -- "[tm] error: name must be lowercase letters/digits/hyphens/underscores (e.g. 'work', 'api-dev')."
    return 1
  fi

  if [[ "$new_name" == "$_TCTL_PRIMARY" ]]; then
    print -u2 -r -- "[tm] error: '$_TCTL_PRIMARY' is reserved for the primary session."
    return 1
  fi

  if [[ "$new_name" != "$current" ]] && _tctl_session_exists "$new_name"; then
    print -u2 -r -- "[tm] error: session '$new_name' already exists."
    return 1
  fi

  if [[ "$new_name" != "$current" ]]; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" rename-session -t "=$current" "$new_name" || return 1
  fi

  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$new_name:" @session_kind persisted 2>/dev/null
  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$new_name:" -u @session_detached_at 2>/dev/null
  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$new_name:" -u @purgatory_expires_at 2>/dev/null
  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" refresh-client -S 2>/dev/null
  return 0
}

# Demotes a persisted session (other than primary) back to ephemeral.
_cmd_demote() {
  local target="${1-}"
  [[ -n "$target" ]] || { print -u2 -r -- "[tm] error: no target session specified."; return 1; }
  _tctl_session_exists "$target" || { print -u2 -r -- "[tm] error: session '$target' not found."; return 1; }

  local REPLY=""
  _tctl_session_kind "$target"
  if [[ "$REPLY" == "primary" ]]; then
    print -u2 -r -- "[tm] error: cannot demote primary session '$target'."
    return 1
  fi

  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$target:" @session_kind ephemeral 2>/dev/null
  local attached=""
  attached="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "=$target:" -p '#{session_attached}' 2>/dev/null)"
  if (( ${attached:-0} == 0 )); then
    _tctl_now
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=$target:" @session_detached_at "$REPLY" 2>/dev/null
    _cmd_reap
  fi
  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" refresh-client -S 2>/dev/null
  return 0
}

# Builds the common CLI args for invoking the native tmux-tui binary.
_tctl_tui_cmd() {
  local subcmd="$1" current="${2-}" client_tty="${3-}" extra="${4-}"
  local -a argv=("$_TCTL_TUI_BIN" "$subcmd" "--tmux" "$_TCTL_TMUX" "--primary" "$_TCTL_PRIMARY" "--grace" "$_TCTL_GRACE_LIMIT" "--ctl" "${_TCTL_DIR}/session-ctl.zsh")
  [[ -n "${TMUX_SESSION_SOCKET-}" ]] && argv+=("--socket" "$TMUX_SESSION_SOCKET")
  [[ -n "$current" ]] && argv+=("--current" "$current")
  [[ -n "$client_tty" ]] && argv+=("--client" "$client_tty")
  [[ -n "$extra" ]] && argv+=("$extra")
  REPLY="${(j: :)${(@q)argv}}"
}

# Launches a floating tmux popup detached from the caller (e.g. run-shell -b)
# so the hook job exits immediately with 0 instead of blocking for the popup's
# lifetime and risking SIGHUP ("returned 1" in tmux view-mode).
_tctl_open_popup() {
  local client_tty="$1" width="$2" height="$3" title="$4" cmd="$5"
  local -a c_flag=()
  [[ -n "$client_tty" ]] && c_flag=(-c "$client_tty")

  (
    trap '' HUP
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
      display-popup "${c_flag[@]}" -C \; \
      display-popup "${c_flag[@]}" -E \
      -w "$width" -h "$height" \
      -b rounded \
      -S "fg=blue,bg=terminal" \
      -s "fg=terminal,bg=terminal" \
      -T "$title" \
      "$cmd" </dev/null >/dev/null 2>&1
  ) &!
  return 0
}

# Opens the centered Persist / Rename Session popup inside tmux.
_cmd_persist_popup() {
  local current="${1-}"
  local client_tty="${2-}"
  if [[ -z "$current" ]]; then
    current="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p '#{session_name}' 2>/dev/null)"
  fi
  if [[ -z "$client_tty" ]]; then
    client_tty="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p '#{client_tty}' 2>/dev/null)"
  fi
  _tctl_ensure_tui || return 1

  local REPLY=""
  _tctl_session_kind "$current"
  [[ "$REPLY" == "internal" ]] && return 0
  local -i width=62 height=13
  if [[ "$REPLY" == "primary" ]]; then
    width=54
    height=10
  fi

  _tctl_tui_cmd persist "$current" "$client_tty"
  _tctl_open_popup "$client_tty" "$width" "$height" "#[align=centre] PERSIST SESSION " "$REPLY"
}

# Opens the floating Session Picker popup inside tmux (Ctrl+S / Prefix+s / tm pick).
_cmd_pick_popup() {
  local current="${1-}"
  local client_tty="${2-}"
  if [[ -z "$current" ]]; then
    current="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p '#{session_name}' 2>/dev/null)"
  fi
  if [[ -z "$client_tty" ]]; then
    client_tty="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p '#{client_tty}' 2>/dev/null)"
  fi
  _tctl_ensure_tui || return 1

  local REPLY=""
  _tctl_tui_cmd pick "$current" "$client_tty"
  _tctl_open_popup "$client_tty" "88%" "80%" "#[align=centre] SESSIONS " "$REPLY"
}

# Shows the homescreen on a client: a hidden per-client session running the animated scenery.
# Leaving it (opening a session, Ctrl+S, Ctrl+Shift+T) destroys it via destroy-unattached.
_cmd_homescreen() {
  local current="${1-}" client_tty="${2-}"
  _tctl_ensure_tui || return 1
  if [[ -z "$client_tty" && -n "${TMUX-}" ]]; then
    client_tty="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p '#{client_tty}' 2>/dev/null)"
  fi

  local tag="${client_tty:t}"
  local name="${_TCTL_HOME_PREFIX}_${${tag//[^A-Za-z0-9_-]/_}:-$$}"
  local -a c_flag=()
  [[ -n "$client_tty" ]] && c_flag=(-c "$client_tty")

  if _tctl_session_exists "$name"; then
    [[ -n "$client_tty" ]] || { "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" attach-session -t "=$name"; return $?; }
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" switch-client "${c_flag[@]}" -t "=$name" 2>/dev/null
    return $?
  fi

  local size="" w="" h=""
  if [[ -n "$client_tty" ]]; then
    size="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message "${c_flag[@]}" -p '#{client_width}x#{client_height}' 2>/dev/null)"
    w="${size%x*}" h="${size#*x}"
  fi
  [[ "$w" == <-> && "$h" == <-> ]] || { w="${COLUMNS:-200}"; h="${LINES:-50}"; }

  local REPLY=""
  _tctl_tui_cmd home "$name" "$client_tty"
  local cmd="$REPLY"
  local -a setup=(
    set-option -t "=${name}:" @session_kind internal \;
    set-option -t "=${name}:" status off \;
    set-option -t "=${name}:" key-table homescreen \;
  )

  if [[ -z "$client_tty" ]]; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" new-session -s "$name" -c "$HOME" "$cmd" \; \
      "${setup[@]}" set-option -t "=${name}:" destroy-unattached on
    return $?
  fi
  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" new-session -d -s "$name" -c "$HOME" -x "$w" -y "$h" "$cmd" \; \
    "${setup[@]}" switch-client "${c_flag[@]}" -t "=${name}" \; \
    set-option -t "=${name}:" destroy-unattached on 2>/dev/null
}

# Resurrects ALL live 60s Purgatory items (sessions, tabs, and panes) in one shot,
# landing on the most recently closed target session.
_cmd_reopen_all() {
  local current="${1-}" client_tty="${2-}"
  _cmd_reap

  local -a c_flag=() t_flag=()
  if [[ -n "$client_tty" ]]; then
    c_flag=(-c "$client_tty")
    t_flag=(-t "$client_tty")
  fi

  local -i restored=0 newest_ts=-1 newest_seq=-1
  local newest_sess=""

  # 1. Un-expire all detached non-primary sessions in Purgatory first so stashed panes find them alive
  local sname="" skind="" satt="" sexp="" sdet="" sseq=""
  while IFS=$'\x1f' read -r sname skind satt sexp sdet sseq; do
    [[ -n "$sname" && "$sname" != "$_TCTL_PURGATORY" && "$sname" != "$_TCTL_PRIMARY" && "$skind" != "primary" ]] || continue
    (( ${satt:-0} == 0 )) || continue
    [[ "$sexp" == <-> ]] || sexp=0
    (( sexp > 0 )) || continue
    [[ "$sdet" == <-> ]] || sdet=0
    [[ "$sseq" == <-> ]] || sseq=0
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
      set-option -t "=${sname}:" -u @session_detached_at \; \
      set-option -t "=${sname}:" -u @purgatory_expires_at \; \
      set-option -t "=${sname}:" -u @purgatory_seq 2>/dev/null
    (( ++restored ))
    if (( sdet > newest_ts || (sdet == newest_ts && sseq > newest_seq) )); then
      newest_ts=$sdet; newest_seq=$sseq; newest_sess="$sname"
    fi
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-sessions \
    -F $'#{session_name}\x1f#{@session_kind}\x1f#{session_attached}\x1f#{@purgatory_expires_at}\x1f#{@session_detached_at}\x1f#{@purgatory_seq}' 2>/dev/null)

  # 2. Collect all stashed __purgatory panes & tabs, sort oldest -> newest so order is preserved
  local -a win_rows=()
  local wid="" pkind="" psess="" pwid="" psplit="" pclosed="" pseq=""
  while IFS=$'\x1f' read -r wid pkind psess pwid psplit pclosed pseq; do
    [[ -n "$wid" ]] || continue
    [[ "$pclosed" == <-> ]] || pclosed=0
    [[ "$pseq" == <-> ]] || pseq=0
    [[ -n "$pkind" ]] || pkind="window"
    win_rows+=("$(printf '%012d\x1f%09d\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s' \
      "$pclosed" "$pseq" "$wid" "$pkind" "$psess" "$pwid" "$psplit")")
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-windows -t "=${_TCTL_PURGATORY}" \
    -F $'#{window_id}\x1f#{@purgatory_kind}\x1f#{@purgatory_session}\x1f#{@purgatory_window_id}\x1f#{@purgatory_split}\x1f#{@purgatory_closed_at}\x1f#{@purgatory_seq}' 2>/dev/null)

  local adopted_sess=""
  local -a sorted_wins=("${(on)win_rows[@]}")
  local row="" _ts="" _sq="" opt=""
  for row in "${sorted_wins[@]}"; do
    [[ -n "$row" ]] || continue
    IFS=$'\x1f' read -r _ts _sq wid pkind psess pwid psplit <<< "$row"
    local -i ts_i=$(( 10#${_ts:-0} )) sq_i=$(( 10#${_sq:-0} ))
    local target_sess=""

    if [[ -n "$psess" ]] && _tctl_session_exists "$psess"; then
      target_sess="$psess"
    else
      if [[ -z "$adopted_sess" ]]; then
        local REPLY=""
        _tctl_generate_cvcv
        adopted_sess="$REPLY"
        local seed=""
        seed="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" new-session -d -s "$adopted_sess" -P -F '#{window_id}' 2>/dev/null)" || continue
        "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
          set-option -t "=${adopted_sess}:" @session_kind ephemeral \; \
          move-window -d -s "$wid" -t "=${adopted_sess}:" \; \
          kill-window -t "$seed" 2>/dev/null || continue
        target_sess="$adopted_sess"
        for opt in kind session window_id split label panes closed_at expires_at seq; do
          "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -wt "$wid" -u "@purgatory_${opt}" 2>/dev/null
        done
        (( ++restored ))
        if (( ts_i > newest_ts || (ts_i == newest_ts && sq_i >= newest_seq) )); then
          newest_ts=$ts_i; newest_seq=$sq_i; newest_sess="$target_sess"
        fi
        continue
      fi
      target_sess="$adopted_sess"
    fi

    if [[ "$pkind" == "pane" ]]; then
      local target_win=""
      if [[ -n "$pwid" ]]; then
        local ws=""
        ws="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "$pwid" -p '#{session_name}' 2>/dev/null)"
        [[ "$ws" == "$target_sess" ]] && target_win="$pwid"
      fi
      [[ -n "$target_win" ]] || target_win="=${target_sess}:"
      local jflag="-h"
      [[ "$psplit" == "v" ]] && jflag="-v"
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" join-pane "$jflag" -s "$wid" -t "$target_win" 2>/dev/null || \
        "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" join-pane -s "$wid" -t "$target_win" 2>/dev/null || \
        "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" move-window -d -s "$wid" -t "=${target_sess}:" 2>/dev/null
    else
      "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" move-window -d -s "$wid" -t "=${target_sess}:" 2>/dev/null
      for opt in kind session window_id split label panes closed_at expires_at seq; do
        "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -wt "$wid" -u "@purgatory_${opt}" 2>/dev/null
      done
    fi

    (( ++restored ))
    if (( ts_i > newest_ts || (ts_i == newest_ts && sq_i >= newest_seq) )); then
      newest_ts=$ts_i; newest_seq=$sq_i; newest_sess="$target_sess"
    fi
  done

  (( restored > 0 )) || return 1

  [[ -n "$newest_sess" ]] || newest_sess="$_TCTL_PRIMARY"
  if [[ -n "${TMUX-}" || -n "$client_tty" ]]; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" switch-client "${c_flag[@]}" -t "=${newest_sess}" 2>/dev/null
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" refresh-client "${t_flag[@]}" -S 2>/dev/null
    local title="Resurrected ${restored} items"
    (( restored == 1 )) && title="Resurrected 1 item"
    local -a nflags=(--current "$newest_sess")
    [[ -n "$client_tty" ]] && nflags+=(--client "$client_tty")
    _cmd_notify --level success --icon "󰊠" \
                --title "$title" --body "Purgatory is now empty" \
                --duration 2600 "${nflags[@]}"
  fi
  return 0
}

# Ensures the primary (`home`) session exists and switches/attaches the client to it.
_cmd_open_home() {
  local client_tty="${1-}"
  local target="$_TCTL_PRIMARY"
  if ! _tctl_session_exists "$target"; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" new-session -d -s "$target" -c "$HOME" || return 1
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" set-option -t "=${target}:" @session_kind primary 2>/dev/null
  else
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
      set-option -t "=${target}:" @session_kind primary \; \
      set-option -t "=${target}:" -u @session_detached_at \; \
      set-option -t "=${target}:" -u @purgatory_expires_at \; \
      set-option -t "=${target}:" -u @purgatory_seq 2>/dev/null
  fi
  local -a c_flag=() t_flag=()
  if [[ -n "$client_tty" ]]; then
    c_flag=(-c "$client_tty")
    t_flag=(-t "$client_tty")
  fi
  if [[ -n "${TMUX-}" || -n "$client_tty" ]]; then
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" switch-client "${c_flag[@]}" -t "=${target}" 2>/dev/null || return 1
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" refresh-client "${t_flag[@]}" -S 2>/dev/null
  else
    "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" attach-session -t "=${target}"
  fi
}

# Creates a fresh ephemeral session and switches the client to it (homescreen "new").
_cmd_new_ephemeral() {
  local client_tty="${1-}"
  local REPLY=""
  _tctl_generate_cvcv
  local name="$REPLY"
  local -a c_flag=()
  [[ -n "$client_tty" ]] && c_flag=(-c "$client_tty")
  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" new-session -d -s "$name" -c "$HOME" \; \
    set-option -t "=${name}:" @session_kind ephemeral \; \
    switch-client "${c_flag[@]}" -t "=${name}" 2>/dev/null
}

# Runs the Session Picker inline on the current TTY (for shells outside tmux).
_cmd_pick_inline() {
  _tctl_ensure_tui || return 1
  local -a argv=("$_TCTL_TUI_BIN" "pick" "--attach" "--tmux" "$_TCTL_TMUX" "--primary" "$_TCTL_PRIMARY" "--grace" "$_TCTL_GRACE_LIMIT" "--ctl" "${_TCTL_DIR}/session-ctl.zsh")
  [[ -n "${TMUX_SESSION_SOCKET-}" ]] && argv+=("--socket" "$TMUX_SESSION_SOCKET")
  "${argv[@]}"
}

# Cleanly dismisses any live floating toast on $1 (client_tty) without spawning tmux if none exists.
_tctl_dismiss_notify() {
  local client_tty="${1-}"
  [[ -x "$_TCTL_TUI_BIN" ]] || return 0
  local -a cmd=("$_TCTL_TUI_BIN" "notify" "--dismiss" "--tmux" "$_TCTL_TMUX")
  [[ -n "${TMUX_SESSION_SOCKET-}" ]] && cmd+=("--socket" "$TMUX_SESSION_SOCKET")
  [[ -n "$client_tty" ]] && cmd+=("--client" "$client_tty")
  "${cmd[@]}" >/dev/null 2>&1
  return 0
}

# Shows a floating top-right macOS-style tmux notification card (or updates an existing one in-place).
_cmd_notify() {
  _tctl_ensure_tui || return 0
  local has_pane=0 has_client=0 client_arg="" current_arg=""
  local -i i=1
  while (( i <= $# )); do
    case "${@[$i]}" in
      --pane) has_pane=1 ;;
      --client) has_client=1; (( i + 1 <= $# )) && client_arg="${@[$((i + 1))]}" ;;
      --current|-c) (( i + 1 <= $# )) && current_arg="${@[$((i + 1))]}" ;;
    esac
    (( ++i ))
  done
  local pane_id=""
  if (( ! has_pane || ! has_client )); then
    local REPLY="" target_sess="$current_arg"
    if [[ -z "$target_sess" && -n "$client_arg" ]] && _tctl_client_session "$client_arg"; then
      target_sess="$REPLY"
    fi
    local meta=""
    if [[ -n "$target_sess" ]]; then
      meta="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "=${target_sess}:" -p $'#{pane_id}\t#{client_tty}' 2>/dev/null)"
    else
      meta="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -p $'#{pane_id}\t#{client_tty}' 2>/dev/null)"
    fi
    local resolved_pane="" resolved_client=""
    IFS=$'\t' read -r resolved_pane resolved_client <<< "$meta"
    (( ! has_pane )) && pane_id="$resolved_pane"
    if (( ! has_client )) && [[ -n "$resolved_client" ]]; then
      client_arg="$resolved_client"
    fi
  fi
  local -a cmd=("$_TCTL_TUI_BIN" "notify" "--tmux" "$_TCTL_TMUX" "--primary" "$_TCTL_PRIMARY" "--grace" "$_TCTL_GRACE_LIMIT" "--ctl" "${_TCTL_DIR}/session-ctl.zsh")
  [[ -n "${TMUX_SESSION_SOCKET-}" ]] && cmd+=("--socket" "$TMUX_SESSION_SOCKET")
  [[ -n "$pane_id" ]] && cmd+=("--pane" "$pane_id")
  (( ! has_client )) && [[ -n "$client_arg" ]] && cmd+=("--client" "$client_arg")
  cmd+=("$@")
  "${cmd[@]}" >/dev/null 2>&1
  return 0
}


# ==============================================================================
# Entrypoint
# ==============================================================================

# Formats a duration in seconds as `42s`, `2m 14s`, or `1h 03m`.
_tctl_format_duration() {
  local -i secs="${1:-0}"
  if (( secs < 60 )); then
    REPLY="${secs}s"
  elif (( secs < 3600 )); then
    REPLY="$(( secs / 60 ))m $(( secs % 60 ))s"
  else
    REPLY="$(( secs / 3600 ))h ${(l:2::0:)$(( secs % 3600 / 60 ))}m"
  fi
}

# Long-command toast: tells every attached client that a command in $1 (pane_id) finished.
# Clients on the same session see "<icon> here" in the card's top border; clients on
# other sessions see the originating session's name. The client already watching the
# pane (focused, same pane) is skipped. Ctrl+C (130) and Ctrl+Z (148) are never news.
_cmd_cmd_done() {
  local pane="${1-}" exit_code="${2-0}" secs="${3-0}" cmdline="${4-}"
  [[ -n "$pane" && "$secs" == <-> && "$exit_code" == <-> ]] || return 0
  [[ "$exit_code" == (130|148) ]] && return 0

  local meta="" src_sess="" src_kind="" win_idx=""
  meta="$("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" display-message -t "$pane" -p $'#{session_name}\x1f#{@session_kind}\x1f#{window_index}' 2>/dev/null)" || return 0
  IFS=$'\x1f' read -r src_sess src_kind win_idx <<< "$meta"
  [[ -n "$src_sess" && "$src_sess" != __* ]] || return 0

  local title="${${cmdline//[[:space:]]##/ }## }"
  [[ -n "$title" ]] || title="Command"

  local REPLY=""
  _tctl_format_duration "$secs"
  local dur="$REPLY" level="success" body=""
  if (( exit_code == 0 )); then
    body="Finished in ${dur} · tab ${win_idx}"
  else
    level="error"
    body="Failed (exit ${exit_code}) after ${dur} · tab ${win_idx}"
  fi

  local sess_icon="󰐃"
  case "${src_kind:-}" in
    primary)   sess_icon="󰋜" ;;
    ephemeral) sess_icon="󰊠" ;;
  esac
  [[ "$src_sess" == "$_TCTL_PRIMARY" ]] && sess_icon="󰋜"

  local ctty="" csess="" cpane="" cflags="" context="" jump_cmd=""
  while IFS=$'\x1f' read -r ctty csess cpane cflags; do
    [[ -n "$ctty" ]] || continue
    [[ "$cpane" == "$pane" && ",${cflags}," == *,focused,* ]] && continue

    if [[ "$csess" == "$src_sess" ]]; then
      context="${sess_icon} here"
    else
      context="${sess_icon} ${src_sess}"
    fi
    jump_cmd="zsh -f ${(q)_TCTL_DIR}/session-ctl.zsh jump ${(q)ctty} ${(q)pane}"
    [[ -n "${TMUX_SESSION_SOCKET-}" ]] && jump_cmd="TMUX_SESSION_SOCKET=${(q)TMUX_SESSION_SOCKET} ${jump_cmd}"

    _cmd_notify --level "$level" --title "$title" --body "$body" --context "$context" \
                --action-key "" --action-label "Jump" --action-cmd "$jump_cmd" \
                --duration 6000 --client "$ctty" --current "$csess" --pane "$cpane"
  done < <("$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" list-clients \
    -F $'#{client_tty}\x1f#{session_name}\x1f#{pane_id}\x1f#{client_flags}' 2>/dev/null)
  return 0
}

# Switches client $1 to the session, tab and pane holding $2 (pane_id).
_cmd_jump() {
  local client_tty="${1-}" pane="${2-}"
  [[ -n "$pane" ]] || return 1
  local -a c_flag=()
  [[ -n "$client_tty" ]] && c_flag=(-c "$client_tty")
  "$_TCTL_TMUX" "${_TCTL_TMUX_ARGS[@]}" \
    switch-client "${c_flag[@]}" -t "$pane" \; \
    select-window -t "$pane" \; \
    select-pane -t "$pane" 2>/dev/null
}

_tctl_resolve_tmux || {
  print -u2 -r -- "[tm] error: tmux not installed."
  return 1
}

local subcmd="${1-}"
(( $# )) && shift

{
  case "$subcmd" in
    launch)        _cmd_launch "$@" ;;
    on-create)     _cmd_on_create "$@" ;;
    on-detach)     _cmd_on_detach "$@" ;;
    detach)        _cmd_detach "$@" ;;
    close)         _cmd_close "$@" ;;
    close-window)  _cmd_close_window "$@" ;;
    quit-session)  _cmd_quit_session "$@" ;;
    reap)          _cmd_reap "$@" ;;
    reopen)        _cmd_reopen "$@" ;;
    reopen-id)     _cmd_reopen_id "$@" ;;
    reopen-all)    _cmd_reopen_all "$@" ;;
    open-home)     _cmd_open_home "$@" ;;
    purgatory)     _cmd_purgatory_list "$@" ;;
    persist)       _cmd_persist "$@" ;;
    demote)        _cmd_demote "$@" ;;
    persist-popup) _cmd_persist_popup "$@" ;;
    pick-popup)    _cmd_pick_popup "$@" ;;
    pick)          _cmd_pick_inline "$@" ;;
    homescreen)    _cmd_homescreen "$@" ;;
    new-ephemeral) _cmd_new_ephemeral "$@" ;;
    notify)        _cmd_notify "$@" ;;
    cmd-done)      _cmd_cmd_done "$@" ;;
    jump)          _cmd_jump "$@" ;;
    *)
      print -u2 -r -- "[session-ctl] usage: session-ctl.zsh <launch|on-create|on-detach|detach|close|close-window|quit-session|reap|reopen|purgatory|persist|demote|persist-popup|pick-popup|pick|homescreen|new-ephemeral|notify|cmd-done|jump>"
      return 1
      ;;
  esac
} always {
  unfunction _tctl_resolve_tmux _tctl_ensure_tui _tctl_now _tctl_valid_name \
             _tctl_session_exists _tctl_homescreen_enabled _tctl_is_homescreen _tctl_needs_adoption \
             _tctl_adopt_window _tctl_leave_session \
             _tctl_client_session _tctl_session_kind _tctl_generate_cvcv \
             _tctl_purgatory_next_seq _tctl_purgatory_wake _tctl_purgatory_count _tctl_dismiss_notify \
             _tctl_mark_session_purgatory _tctl_reopen_action_cmd _tctl_stash_window \
             _tctl_detached_grace_ephemerals _tctl_is_empty_ephemeral _tctl_tui_cmd _tctl_open_popup \
             _cmd_reap _cmd_on_create _cmd_on_detach _cmd_detach _cmd_close _cmd_close_window \
             _cmd_quit_session _cmd_launch _cmd_reopen _cmd_reopen_id _cmd_reopen_all _cmd_open_home _cmd_purgatory_list _cmd_persist _cmd_demote \
             _cmd_persist_popup _cmd_pick_popup _cmd_pick_inline _cmd_homescreen _cmd_new_ephemeral _cmd_notify \
             _tctl_format_duration _cmd_cmd_done _cmd_jump 2>/dev/null
}
} "$@"
