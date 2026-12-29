# ==============================================================================
# qpeek.zsh — Intelligent File Dispatcher with Habit Learning & Zero-Flicker UI
# ==============================================================================

# --- CONFIGURATION ---

# Countdown seconds in the picker for learned pure viewers (0 disables countdown)
typeset -g QPEEK_AUTO_EXEC_TIMEOUT=1.5

# Seconds the post-open bottom bar stays interactive after immediate auto-pick (0 disables)
typeset -g QPEEK_POST_BAR_TIMEOUT=3.0

# Habit-learning certainty thresholds for immediate (0ms) pure auto-pick
typeset -g QPEEK_CERTAIN_STREAK=3
typeset -g QPEEK_CERTAIN_SCORE=2.5
typeset -g QPEEK_CERTAIN_SHARE=0.70
typeset -g QPEEK_CERTAIN_MARGIN=1.5

# Set to 1 to allow 'edit' tier handlers to participate in auto-pick (default 0)
typeset -g QPEEK_AUTO_EDIT=0

# Handler categories: label[:command_or_func], `:ref` expands another category.
# Note: 'editor' resolves $EDITOR dynamically at runtime (never split on load).
typeset -gA QPEEK_HANDLERS=(
  "text"     "bat editor:_qpeek_handler_editor cat less code"
  "markdown" "glow :text"
  "json"     "jless fx jq:_qpeek_handler_jq :text"
  "yaml"     "yq :text"
  "csv"      "vd column:_qpeek_handler_csv_column :text"
  "html"     "w3m lynx elinks :text"
  "log"      "lnav multitail less :text"
  "image"    "chafa viu timg wezterm:_qpeek_handler_wezterm kitty:_qpeek_handler_kitty open:_qpeek_handler_open"
  "video"    "mpv iina vlc open:_qpeek_handler_open"
  "audio"    "mpv open:_qpeek_handler_open"
  "pdf"      "pdftotext:_qpeek_handler_pdftotext open:_qpeek_handler_open"
  "binary"   "hexyl xxd hexdump:_qpeek_handler_hexdump"
  "dir"      "ls:_qpeek_handler_ls tree yazi"

  # Archive: safe read-only listing first, extraction second (never auto-exec!)
  "archive"  "list:_qpeek_handler_list_archive extract:_qpeek_handler_extract"

  # Source code: view safely or execute explicitly (exec handlers NEVER auto-run!)
  "sh"       "bash:bash :text"
  "zsh"      "zsh:zsh :text"
  "python"   "python:python3 :text"
  "ts"       "bun:bun :text"
  "c"        "c:_qpeek_handler_run_c :text"
  "cpp"      "cpp:_qpeek_handler_run_cpp :text"
  "rust"     "rust:_qpeek_handler_run_rust :text"
  "go"       "go:_qpeek_handler_run_go :text"
)

# Explicit safety tier per handler label.
# ONLY 'pure' (immutable, read-only) handlers may auto-pick immediately or count down!
# Unknown labels fail safe as 'exec'.
typeset -gA QPEEK_HANDLER_TIERS=(
  bat        pure
  cat        pure
  less       pure
  glow       pure
  jless      pure
  fx         pure
  jq         pure
  yq         pure
  vd         pure
  column     pure
  w3m        pure
  lynx       pure
  elinks     pure
  lnav       pure
  multitail  pure
  chafa      pure
  viu        pure
  timg       pure
  wezterm    pure
  kitty      pure
  mpv        pure
  iina       pure
  vlc        pure
  open       pure
  pdftotext  pure
  hexyl      pure
  xxd        pure
  hexdump    pure
  list       pure
  tree       pure
  yazi       pure
  ls         pure

  editor     edit
  code       edit

  extract    mutate

  bash       exec
  zsh        exec
  python     exec
  bun        exec
  c          exec
  cpp        exec
  rust       exec
  go         exec
)

typeset -gA QPEEK_MAP=(
  "txt conf cfg ini env toml xml sql h hpp"            "text"
  "md markdown mdx"                                    "markdown"
  "json jsonc jsonl"                                   "json"
  "yml yaml"                                           "yaml"
  "log"                                                "log"
  "csv tsv"                                            "csv"
  "png jpg jpeg gif webp svg bmp avif heic heif tif tiff ico" "image"
  "mp4 mov mkv webm avi m4v flv wmv"                   "video"
  "mp3 flac wav m4a ogg opus aac"                      "audio"
  "pdf"                                                "pdf"
  "zip tar gz bz2 xz tgz tbz2 txz 7z rar zst deb z dmg pkg" "archive"
  "html htm"                                           "html"
  "bin exe dll so dylib a o class pyc wasm"            "binary"

  "sh"                                                 "sh"
  "zsh"                                                "zsh"
  "py"                                                 "python"
  "ts tsx"                                             "ts"
  "c"                                                  "c"
  "cpp cc cxx"                                         "cpp"
  "rs"                                                 "rust"
  "go"                                                 "go"
)

# Flatten extension map and install suffix aliases inside an anonymous function
# so zero temporary loop variables leak into the user's shell.
typeset -gA _QPEEK_FLAT_MAP
() {
  local exts ext l_ext target_handler
  for exts in "${(@k)QPEEK_MAP}"; do
    target_handler="${QPEEK_MAP[$exts]}"
    for ext in ${(s: :)exts}; do
      l_ext="${ext:l}"
      _QPEEK_FLAT_MAP[$l_ext]="$target_handler"
      alias -s "$l_ext"="qpeek"
    done
  done
}

# ==============================================================================
# Usage & Helpers
# ==============================================================================

__qpeek_usage() {
  local -i fd=${1:-1}
  _qlib_cli_help $fd "qpeek" "Intelligent file dispatcher with habit learning & zero-flicker UI" \
    "qpeek [options] <file|dir> [handler_args...]
qpeek - | --last
qpeek --stats [ext]
qpeek --pin <ext> <handler> | --unpin <ext> | --ask <ext> | --forget <ext|--all>" \
"
Options:
  -p, --pick              Always open interactive picker (bypass auto-pick)
  -P, --pop               Open preview in a centered tmux floating pane (inline outside tmux)
  -w, --with=<handler>    Run a specific handler directly (records habit)
  -,  --last              Re-open picker for the most recently peeked file
      --stats [ext]       Show learned habit scores, streaks & auto-pick status
      --pin <ext> <h>     Pin a handler for an extension/context
      --unpin <ext>       Clear pin for an extension/context
      --ask <ext>         Toggle always-ask mode (disables auto-pick for <ext>)
      --forget <ext>      Forget learned habit for <ext> (or '--all')
      --clear-cache       Alias for '--forget --all'
  -h, --help              Show this help message

Safety Model:
  Only immutable, read-only viewers (cyan pills) can auto-pick immediately
  or count down. Editors (blue), code runners (green), and extractors (yellow)
  always require explicit confirmation.

Post-Open Bar (after immediate inline auto-pick):
  ←/→/Tab  Switch handler    1-9    Switch immediately    Enter  Dismiss/open
  Space    Freeze timer & show pin/ask/reset/rerun actions
  Any printable key dismisses the bar and passes straight into your next prompt.

Examples:
  q photo.jpg
  q photo.jpg --pop
  q -p script.py
  q --stats
  q --pin jpg chafa"
}

__qpeek_habits_file() {
  _qlib_state_dir qpeek
  REPLY="${REPLY}/habits.tsv"
}

__qpeek_last_file() {
  _qlib_state_dir qpeek
  REPLY="${REPLY}/last.tsv"
}

# Returns the safety tier for a handler label (defaults fail-safe to 'exec').
__qpeek_tier() {
  REPLY="${QPEEK_HANDLER_TIERS[$1]:-exec}"
}

# Returns 0 if a handler label is eligible for automatic execution.
__qpeek_is_auto_eligible() {
  local tier="${QPEEK_HANDLER_TIERS[$1]:-exec}"
  [[ "$tier" == "pure" ]] && return 0
  (( ${QPEEK_AUTO_EDIT:-0} )) && [[ "$tier" == "edit" ]] && return 0
  return 1
}

# Recursively expands a handler category into caller's 'reply' array (zero forks, deduplicated).
__qpeek_expand() {
  emulate -L zsh
  local target="$1"
  local raw_str="${QPEEK_HANDLERS[$target]:-${QPEEK_HANDLERS[text]}}"
  local -a words=(${(z)raw_str})
  local word
  for word in "${words[@]}"; do
    if [[ "$word" == :* ]]; then
      __qpeek_expand "${word:1}"
    else
      local lbl="${word%%:*}"
      if (( ! ${_qpeek_seen_lbls[(Ie)$lbl]} )); then
        _qpeek_seen_lbls+=("$lbl")
        reply+=("$word")
      fi
    fi
  done
}

# Parses a shell command string (e.g. $EDITOR or $PAGER) with quote removal and
# leading VAR=val env assignments. Populates caller's _qpeek_cmd_env and _qpeek_cmd_argv.
__qpeek_parse_cmd() {
  emulate -L zsh
  setopt extended_glob
  _qpeek_cmd_env=()
  _qpeek_cmd_argv=()
  local raw_str="${1:-}"
  [[ -n "$raw_str" ]] || return 1
  local -a tokens=(${(z)raw_str})
  local -a unquoted=("${(@Q)tokens}")
  local tok=""
  local -i seen_cmd=0
  for tok in "${unquoted[@]}"; do
    [[ -z "$tok" ]] && continue
    if (( ! seen_cmd )) && [[ "$tok" == [A-Za-z_][A-Za-z0-9_]#=* ]]; then
      _qpeek_cmd_env+=("$tok")
    else
      seen_cmd=1
      _qpeek_cmd_argv+=("$tok")
    fi
  done
  (( $#_qpeek_cmd_argv > 0 ))
}

# Resolves a handler label across ALL QPEEK_HANDLERS categories (for explicit -w overrides).
__qpeek_resolve_any_handler() {
  emulate -L zsh
  local want="$1" cat="" word=""
  for cat in "${(@k)QPEEK_HANDLERS}"; do
    for word in ${(z)QPEEK_HANDLERS[$cat]}; do
      [[ "$word" == :* ]] && continue
      if [[ "${word%%:*}" == "$want" ]]; then
        REPLY="$word"
        return 0
      fi
    done
  done
  REPLY=""
  return 1
}

# Returns 0 if the post-open bottom bar should be shown after running $1 ($2 = elapsed sec).
# Never shows after fullscreen TUIs, editors, pagers, GUI apps, or interactive commands!
__qpeek_should_show_post_bar() {
  emulate -L zsh
  local lbl="$1"
  local -F elapsed="${2:-0.0}"
  (( QPEEK_POST_BAR_TIMEOUT <= 0.0 )) && return 1

  case "$lbl" in
    # Fullscreen TUIs, pagers, editors, media players, GUI apps, and non-pure actions
    less|jless|fx|vd|lnav|multitail|w3m|lynx|elinks|yazi|mpv|editor|code|open|iina|vlc|extract|bash|zsh|python|bun|c|cpp|rust|go)
      return 1
      ;;
    # Pager-capable viewers: skip if an interactive pager ran or user spent >= 1.2s inside it
    bat)
      (( elapsed >= 1.2 )) && return 1
      local eff_pager="${BAT_PAGER:-${PAGER:-less}}"
      local -a _qpeek_cmd_env=() _qpeek_cmd_argv=()
      __qpeek_parse_cmd "$eff_pager" && [[ "${_qpeek_cmd_argv[1]:t}" != "cat" ]] && (( elapsed >= 0.4 )) && return 1
      return 0
      ;;
    jq|column|pdftotext)
      (( elapsed >= 1.2 )) && return 1
      local -a _qpeek_cmd_env=() _qpeek_cmd_argv=()
      __qpeek_parse_cmd "${PAGER:-less}" && [[ "${_qpeek_cmd_argv[1]:t}" != "cat" ]] && return 1
      return 0
      ;;
    *)
      (( elapsed >= 2.0 )) && return 1
      return 0
      ;;
  esac
}

# Returns 0 when handler writes inline terminal output that should have
# 1 empty line above and 1 empty line below on an interactive TTY.
__qpeek_should_pad_output() {
  emulate -L zsh
  [[ -t 1 && -z "${QPEEK_NO_PAD:-}" ]] || return 1
  local lbl="$1"
  case "$lbl" in
    # Fullscreen TUIs, editors, interactive pagers, media players, detached GUI apps
    less|jless|fx|vd|lnav|multitail|w3m|lynx|elinks|yazi|mpv|editor|code|open|iina|vlc)
      return 1
      ;;
    jq|column|pdftotext)
      local -a _qpeek_cmd_env=() _qpeek_cmd_argv=()
      __qpeek_parse_cmd "${PAGER:-less}" && [[ "${_qpeek_cmd_argv[1]:t}" != "cat" ]] && return 1
      return 0
      ;;
    *)
      return 0
      ;;
  esac
}

# Checks whether handler command ($1 = label:cmd or cmd) is currently usable (zero forks).
__qpeek_cmd_available() {
  emulate -L zsh
  local raw="$1"
  local label="${raw%%:*}"
  local cmd="${raw#*:}"

  case "$cmd" in
    _qpeek_handler_editor)
      local ed="${EDITOR:-${VISUAL:-vi}}"
      local -a _qpeek_cmd_env=() _qpeek_cmd_argv=()
      __qpeek_parse_cmd "$ed" || return 1
      local bin="${_qpeek_cmd_argv[1]}"
      (( $+commands[$bin] || $+functions[$bin] || $+builtins[$bin] )) || [[ -x "$bin" && ! -d "$bin" ]]
      return $?
      ;;
    _qpeek_handler_jq)        (( $+commands[jq] )) ;;
    _qpeek_handler_csv_column)(( $+commands[column] )) ;;
    _qpeek_handler_hexdump)   (( $+commands[hexdump] )) ;;
    _qpeek_handler_wezterm)   [[ "${TERM_PROGRAM:-}" == "WezTerm" ]] && (( $+commands[wezterm] )) ;;
    _qpeek_handler_kitty)     (( $+commands[kitty] )) ;;
    _qpeek_handler_pdftotext) (( $+commands[pdftotext] )) ;;
    _qpeek_handler_open)      (( $+commands[open] || $+commands[xdg-open] )) ;;
    _qpeek_handler_ls)        (( $+commands[eza] || $+commands[ls] )) ;;
    _qpeek_handler_list_archive) (( $+commands[tar] || $+commands[unzip] || $+commands[7z] || $+commands[unrar] || $+commands[ar] )) ;;
    _qpeek_handler_extract)   (( $+commands[tar] || $+commands[unzip] || $+commands[7z] || $+commands[unrar] || $+commands[ar] )) ;;
    _qpeek_handler_run_c)     (( $+commands[cc] || $+commands[clang] || $+commands[gcc] )) ;;
    _qpeek_handler_run_cpp)   (( $+commands[c++] || $+commands[clang++] || $+commands[g++] )) ;;
    _qpeek_handler_run_rust)  (( $+commands[rustc] )) ;;
    _qpeek_handler_run_go)    (( $+commands[go] )) ;;
    *)
      (( $+commands[$cmd] || $+functions[$cmd] || $+builtins[$cmd] )) || [[ -x "$cmd" && ! -d "$cmd" ]]
      ;;
  esac
}

# Resolves context key and handler category for a target path.
# Sets caller's: qpeek_ctx, qpeek_category, qpeek_ext_display
__qpeek_classify() {
  emulate -L zsh
  setopt extended_glob
  local target="$1"
  local is_ssh=0
  [[ -n "${SSH_CLIENT:-}" || -n "${SSH_TTY:-}" || -n "${SSH_CONNECTION:-}" ]] && is_ssh=1

  if [[ -d "$target" ]]; then
    qpeek_category="dir"
    qpeek_ext_display="dir"
    qpeek_ctx="dir"
    (( is_ssh )) && qpeek_ctx+="@ssh"
    return 0
  fi

  local base="${target:t:l}"
  local ext=""

  # Compound archive extensions first
  case "$base" in
    *.tar.gz)  ext="tar.gz" ;;
    *.tar.bz2) ext="tar.bz2" ;;
    *.tar.xz)  ext="tar.xz" ;;
    *.tar.zst) ext="tar.zst" ;;
    *.*)       ext="${target:e:l}" ;;
  esac

  if [[ "$base" == ".env" || "$base" == .env.* ]]; then
    qpeek_category="text"
    qpeek_ext_display="env"
    qpeek_ctx="ext:env"
  elif [[ -n "$ext" && "$base" != ".$ext" && "$ext" == [a-z0-9._+-]## ]]; then
    local map_ext="${ext##*.}"
    [[ "$ext" == tar.* ]] && map_ext="tar"
    qpeek_category="${_QPEEK_FLAT_MAP[$map_ext]:-text}"
    qpeek_ext_display="$ext"
    qpeek_ctx="ext:${ext}"
  else
    case "$base" in
      makefile|gnumakefile) qpeek_category="text"; qpeek_ext_display="makefile"; qpeek_ctx="name:makefile" ;;
      dockerfile)           qpeek_category="text"; qpeek_ext_display="dockerfile"; qpeek_ctx="name:dockerfile" ;;
      *)
        local mime=""
        (( $+commands[file] )) && mime="$(file -L --brief --mime-type -- "$target" 2>/dev/null)"
        [[ "$mime" == "inode/x-empty" ]] && mime="text/plain"
        case "$mime" in
          image/*)              qpeek_category="image" ;;
          application/pdf)      qpeek_category="pdf" ;;
          text/x-python*)       qpeek_category="python" ;;
          text/x-shellscript*)  qpeek_category="sh" ;;
          application/json)     qpeek_category="json" ;;
          application/zip|application/x-tar|application/gzip|application/x-7z-compressed)
                                qpeek_category="archive" ;;
          application/octet-stream) qpeek_category="binary" ;;
          *)                    qpeek_category="text" ;;
        esac
        qpeek_ext_display="${mime:-text}"
        qpeek_ctx="mime:${mime:-text/plain}"
        ;;
    esac
  fi

  if (( is_ssh )) && [[ "$qpeek_category" == (image|pdf|text) ]]; then
    qpeek_ctx+="@ssh"
  fi
}

# Normalizes a user-supplied extension/context key (e.g. 'jpg' or '.jpg' -> 'ext:jpg').
__qpeek_norm_ctx() {
  emulate -L zsh
  local raw="${1:l}"
  raw="${raw#.}"
  if [[ "$raw" == (ext:*|name:*|mime:*|dir|dir@ssh) ]]; then
    REPLY="$raw"
  elif [[ "$raw" == (makefile|gnumakefile|dockerfile) ]]; then
    REPLY="name:${raw}"
  else
    REPLY="ext:${raw}"
  fi
}

# ==============================================================================
# Habit-Learning Engine (Pure Zsh, Exponential Half-Life Decay)
# ==============================================================================

# Half-life = 14 days (1,209,600 seconds)
typeset -g _QPEEK_HALF_LIFE=1209600.0

# Computes time-decayed effective score into REPLY (pure Zsh float, zero forks).
__qpeek_decay_score() {
  emulate -L zsh
  local -F score=${1:-0.0}
  local -i last_ts=${2:-0} now=${3:-0}
  local -i dt=$(( now - last_ts ))
  if (( dt <= 0 || score <= 0.0 )); then
    REPLY="$score"
    return 0
  fi

  if zmodload -F zsh/mathfunc f:exp 2>/dev/null; then
    local -F eff=$(( score * exp(-0.69314718 * dt / _QPEEK_HALF_LIFE) ))
    REPLY="$eff"
  else
    # Pure arithmetic piecewise fallback if zsh/mathfunc is unavailable
    local -F halvings=$(( dt / _QPEEK_HALF_LIFE ))
    local -i whole=${halvings%.*}
    local -F frac=$(( halvings - whole ))
    local -F eff=$score
    local -i i
    for (( i = 0; i < whole && i < 20; i++ )); do
      (( eff *= 0.5 ))
    done
    (( eff *= (1.0 - 0.5 * frac) ))
    REPLY="$eff"
  fi
}

# Loads all habit records into caller's associative arrays keyed by "${ctx}|${handler}":
#   _h_score, _h_streak, _h_uses, _h_ts, _h_flag, _h_ctxs (unique ctx list)
__qpeek_habits_load() {
  emulate -L zsh
  local REPLY
  __qpeek_habits_file
  local file="$REPLY"
  [[ -r "$file" ]] || return 0

  local line ctx h sc st us ts fl k
  while IFS=$'\t' read -r ctx h sc st us ts fl; do
    [[ -z "$ctx" || "$ctx" == \#* || -z "$h" ]] && continue
    k="${ctx}|${h}"
    _h_score[$k]="${sc:-0}"
    _h_streak[$k]="${st:-0}"
    _h_uses[$k]="${us:-0}"
    _h_ts[$k]="${ts:-0}"
    _h_flag[$k]="${fl:-0}"
  done < "$file"
}

# Saves all habit records atomically from caller's _h_* maps.
__qpeek_habits_save() {
  emulate -L zsh
  local LC_NUMERIC=C
  local REPLY
  __qpeek_habits_file
  local file="$REPLY"
  local out="# qpeek-habits v1"$'\n'"# ctx	handler	score	streak	uses	last_ts	flag"$'\n'
  local k ctx h sc_fmt
  for k in "${(@ko)_h_score}"; do
    ctx="${k%%|*}"
    h="${k#*|}"
    printf -v sc_fmt '%.4f' "${_h_score[$k]:-0}"
    out+="${ctx}"$'\t'"${h}"$'\t'"${sc_fmt}"$'\t'"${_h_streak[$k]:-0}"$'\t'"${_h_uses[$k]:-0}"$'\t'"${_h_ts[$k]:-0}"$'\t'"${_h_flag[$k]:-0}"$'\n'
  done
  _qlib_cache_write_atomic "$file" "$out"
}

# Records a selection for ctx.
# Usage: __qpeek_habit_record <ctx> <chosen_label> [overridden_label]
__qpeek_habit_record() {
  (( ${QPEEK_NO_RECORD:-0} )) && return 0
  emulate -L zsh
  zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null
  local ctx="$1" chosen="$2" overridden="${3:-}"
  local -i now=$EPOCHSECONDS

  local -A _h_score=() _h_streak=() _h_uses=() _h_ts=() _h_flag=()
  __qpeek_habits_load

  local k h REPLY
  # Decay all existing entries for this context to 'now'
  for k in "${(@k)_h_score}"; do
    [[ "${k%%|*}" == "$ctx" ]] || continue
    h="${k#*|}"
    [[ "$h" == "__ctx__" ]] && continue
    __qpeek_decay_score "${_h_score[$k]}" "${_h_ts[$k]}" "$now"
    _h_score[$k]="$REPLY"
    _h_ts[$k]="$now"
    if [[ "$h" != "$chosen" ]]; then
      _h_streak[$k]=0
    fi
  done

  # If user overrode an auto-pick, immediately demote the wrong habit
  # (only auto-clear an explicit manual pin if overriding with another auto-eligible handler)
  if [[ -n "$overridden" && "$overridden" != "$chosen" ]]; then
    local ok="${ctx}|${overridden}"
    if [[ -n "${_h_score[$ok]:-}" ]]; then
      local -F demoted=$(( _h_score[$ok] * 0.40 ))
      _h_score[$ok]="$demoted"
      _h_streak[$ok]=0
      if [[ "${_h_flag[$ok]:-0}" == "pin" ]] && __qpeek_is_auto_eligible "$chosen"; then
        _h_flag[$ok]="0"
      fi
    fi
  fi

  local ck="${ctx}|${chosen}"
  local -F boost=1.0
  [[ -n "$overridden" && "$overridden" != "$chosen" ]] && boost=1.5
  local -F cur=${_h_score[$ck]:-0.0}
  _h_score[$ck]=$(( cur + boost ))
  _h_streak[$ck]=$(( ${_h_streak[$ck]:-0} + 1 ))
  _h_uses[$ck]=$(( ${_h_uses[$ck]:-0} + 1 ))
  _h_ts[$ck]="$now"
  : ${_h_flag[$ck]:=0}

  __qpeek_habits_save
}

# Sets or toggles pin/ask/forget for a context.
# Usage: __qpeek_habit_mutate <pin|unpin|ask|forget> <ctx> [handler]
__qpeek_habit_mutate() {
  emulate -L zsh
  zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null
  local op="$1" ctx="$2" handler="${3:-}"
  local -i now=$EPOCHSECONDS

  local -A _h_score=() _h_streak=() _h_uses=() _h_ts=() _h_flag=()
  __qpeek_habits_load

  local k
  case "$op" in
    pin)
      # Clear any prior pin or always-ask on this ctx
      for k in "${(@k)_h_flag}"; do
        if [[ "${k%%|*}" == "$ctx" ]]; then
          [[ "${_h_flag[$k]}" == "pin" ]] && _h_flag[$k]="0"
        fi
      done
      unset "_h_score[${ctx}|__ctx__]" "_h_streak[${ctx}|__ctx__]" "_h_uses[${ctx}|__ctx__]" "_h_ts[${ctx}|__ctx__]" "_h_flag[${ctx}|__ctx__]"
      local pk="${ctx}|${handler}"
      _h_score[$pk]="${_h_score[$pk]:-3.0}"
      _h_streak[$pk]="${_h_streak[$pk]:-3}"
      _h_uses[$pk]="${_h_uses[$pk]:-1}"
      _h_ts[$pk]="$now"
      _h_flag[$pk]="pin"
      __qpeek_habits_save
      ;;
    unpin)
      for k in "${(@k)_h_flag}"; do
        [[ "${k%%|*}" == "$ctx" && "${_h_flag[$k]}" == "pin" ]] && _h_flag[$k]="0"
      done
      __qpeek_habits_save
      ;;
    ask)
      local ak="${ctx}|__ctx__"
      if [[ "${_h_flag[$ak]:-0}" == "ask" ]]; then
        unset "_h_score[$ak]" "_h_streak[$ak]" "_h_uses[$ak]" "_h_ts[$ak]" "_h_flag[$ak]"
        REPLY="off"
      else
        _h_score[$ak]="0"
        _h_streak[$ak]="0"
        _h_uses[$ak]="0"
        _h_ts[$ak]="$now"
        _h_flag[$ak]="ask"
        REPLY="on"
      fi
      __qpeek_habits_save
      ;;
    forget)
      if [[ "$ctx" == "--all" ]]; then
        local REPLY
        __qpeek_habits_file
        _qlib_cache_remove "$REPLY"
        return 0
      fi
      for k in "${(@k)_h_score}"; do
        if [[ "${k%%|*}" == "$ctx" ]]; then
          unset "_h_score[$k]" "_h_streak[$k]" "_h_uses[$k]" "_h_ts[$k]" "_h_flag[$k]"
        fi
      done
      __qpeek_habits_save
      ;;
  esac
}

# Evaluates available handlers against learned habits for $ctx.
# Sets caller's:
#   qpeek_ranked_avail (sorted array of available "label:cmd" entries)
#   qpeek_decision     ("auto" | "countdown" | "pick")
#   qpeek_pinned_lbl   (pinned handler label, if any)
#   qpeek_always_ask   (0 | 1)
#   qpeek_top_streak   (integer streak of top handler)
__qpeek_evaluate_habits() {
  emulate -L zsh
  zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null
  local ctx="$1"
  shift
  local -a avail=("$@")
  local -i now=$EPOCHSECONDS

  local -A _h_score=() _h_streak=() _h_uses=() _h_ts=() _h_flag=()
  __qpeek_habits_load

  qpeek_always_ask=0
  [[ "${_h_flag[${ctx}|__ctx__]:-0}" == "ask" ]] && qpeek_always_ask=1
  qpeek_pinned_lbl=""

  local -A eff_map=() streak_map=()
  local -F total_eff=0.0
  local opt lbl k REPLY
  for opt in "${avail[@]}"; do
    lbl="${opt%%:*}"
    k="${ctx}|${lbl}"
    if [[ -n "${_h_score[$k]:-}" ]]; then
      __qpeek_decay_score "${_h_score[$k]}" "${_h_ts[$k]}" "$now"
      eff_map[$lbl]="$REPLY"
      streak_map[$lbl]="${_h_streak[$k]:-0}"
      (( total_eff += REPLY ))
      [[ "${_h_flag[$k]:-0}" == "pin" ]] && qpeek_pinned_lbl="$lbl"
    else
      eff_map[$lbl]=0.0
      streak_map[$lbl]=0
    fi
  done

  # Sort available handlers: pinned first, then eff score descending, preserving config order
  local LC_NUMERIC=C
  local -a scored=()
  local -i idx=0
  local -F sort_val=0.0
  local key_str=""
  for opt in "${avail[@]}"; do
    (( idx++ ))
    lbl="${opt%%:*}"
    sort_val=${eff_map[$lbl]}
    [[ "$lbl" == "$qpeek_pinned_lbl" ]] && (( sort_val += 1000000.0 ))
    # Invert idx so tie-breaks keep original config order under descending sort
    printf -v key_str '%014.4f:%04d:%s' "$sort_val" $(( 9999 - idx )) "$opt"
    scored+=("$key_str")
  done

  qpeek_ranked_avail=()
  local row
  for row in "${(@On)scored}"; do
    qpeek_ranked_avail+=("${row#*:*:}")
  done

  local top_opt="${qpeek_ranked_avail[1]:-}"
  local top_lbl="${top_opt%%:*}"
  local second_opt="${qpeek_ranked_avail[2]:-}"
  local second_lbl="${second_opt%%:*}"

  local -F s1=${eff_map[$top_lbl]:-0.0}
  local -F s2=0.0
  [[ -n "$second_lbl" ]] && s2=${eff_map[$second_lbl]:-0.0}
  local -i st1=${streak_map[$top_lbl]:-0}
  local -F share=0.0
  (( total_eff > 0.0 )) && (( share = s1 / total_eff ))
  local -F margin=$(( s1 - s2 ))

  qpeek_top_streak=$st1
  qpeek_decision="pick"

  # Fail-safe gate: NEVER auto-pick or countdown unless top handler is auto-eligible (pure)
  if (( ! qpeek_always_ask )) && __qpeek_is_auto_eligible "$top_lbl"; then
    if [[ "$top_lbl" == "$qpeek_pinned_lbl" ]]; then
      qpeek_decision="auto"
    elif (( st1 >= QPEEK_CERTAIN_STREAK && s1 >= QPEEK_CERTAIN_SCORE && share >= QPEEK_CERTAIN_SHARE && margin >= QPEEK_CERTAIN_MARGIN )); then
      qpeek_decision="auto"
    elif (( s1 >= 1.0 && QPEEK_AUTO_EXEC_TIMEOUT > 0.0 )); then
      qpeek_decision="countdown"
    fi
  fi
}

__qpeek_show_stats() {
  emulate -L zsh
  zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null
  local filter_raw="${1:-}" filter_ctx=""
  if [[ -n "$filter_raw" ]]; then
    local REPLY
    __qpeek_norm_ctx "$filter_raw"
    filter_ctx="$REPLY"
  fi

  local -A _h_score=() _h_streak=() _h_uses=() _h_ts=() _h_flag=()
  __qpeek_habits_load

  local -A c
  _qlib_ansi_palette c 1

  if (( ! $#_h_score )); then
    _qlib_cli_info qpeek "no learned habits yet — open a few files with 'q <file>'"
    return 0
  fi

  local LC_NUMERIC=C
  local -i now=$EPOCHSECONDS
  local -A ctx_totals=() ctx_top1=() ctx_top2=()
  local k ctx h REPLY
  for k in "${(@k)_h_score}"; do
    ctx="${k%%|*}"; h="${k#*|}"
    [[ "$h" == "__ctx__" ]] && continue
    __qpeek_decay_score "${_h_score[$k]}" "${_h_ts[$k]}" "$now"
    (( ctx_totals[$ctx] = ${ctx_totals[$ctx]:-0.0} + REPLY ))
    if (( REPLY >= ${ctx_top1[$ctx]:-0.0} )); then
      ctx_top2[$ctx]="${ctx_top1[$ctx]:-0.0}"
      ctx_top1[$ctx]="$REPLY"
    elif (( REPLY > ${ctx_top2[$ctx]:-0.0} )); then
      ctx_top2[$ctx]="$REPLY"
    fi
  done

  local -i shown=0
  local -F eff=0.0 tot=0.0 sh=0.0 margin=0.0
  local tier="" st="" fl="" status_str="" eff_s="" sh_s=""
  local -a out_lines=()
  for k in "${(@ko)_h_score}"; do
    ctx="${k%%|*}"; h="${k#*|}"
    [[ -n "$filter_ctx" && "$ctx" != "$filter_ctx" && "$ctx" != "${filter_ctx}@ssh" ]] && continue
    if [[ "$h" == "__ctx__" ]]; then
      [[ "${_h_flag[$k]}" == "ask" ]] && out_lines+=("${c[cyan]}${(r:16:)ctx}${c[reset]} ${c[yellow]}(always-ask enabled)${c[reset]}") && (( shown++ ))
      continue
    fi

    __qpeek_decay_score "${_h_score[$k]}" "${_h_ts[$k]}" "$now"
    eff=$REPLY
    tot=${ctx_totals[$ctx]:-0.0}
    sh=0.0
    (( tot > 0.0 )) && (( sh = eff * 100.0 / tot ))
    margin=$(( eff - ${ctx_top2[$ctx]:-0.0} ))

    __qpeek_tier "$h"
    tier="$REPLY"
    st="${_h_streak[$k]:-0}"
    fl="${_h_flag[$k]:-0}"
    status_str="${c[dim]}learning${c[reset]}"

    if [[ "${_h_flag[${ctx}|__ctx__]:-0}" == "ask" ]]; then
      status_str="${c[yellow]}always-ask${c[reset]}"
    elif [[ "$fl" == "pin" ]]; then
      if __qpeek_is_auto_eligible "$h"; then
        status_str="${c[magenta]}${c[star]} pinned (auto)${c[reset]}"
      else
        status_str="${c[magenta]}${c[star]} pinned (manual)${c[reset]}"
      fi
    elif ! __qpeek_is_auto_eligible "$h"; then
      status_str="${c[dim]}manual (${tier})${c[reset]}"
    elif (( st >= QPEEK_CERTAIN_STREAK && eff >= QPEEK_CERTAIN_SCORE && (sh / 100.0) >= QPEEK_CERTAIN_SHARE && margin >= QPEEK_CERTAIN_MARGIN )); then
      status_str="${c[green]}${c[ok]} auto-armed${c[reset]}"
    elif (( eff >= 1.0 )); then
      status_str="${c[cyan]}countdown${c[reset]}"
    fi

    printf -v eff_s '%.2f' "$eff"
    printf -v sh_s '%.0f%%' "$sh"
    out_lines+=("${c[cyan]}${(r:16:)ctx}${c[reset]} ${(r:12:)h} ${(r:7:)tier} ${(r:7:)eff_s} ${(r:7:)st} ${(r:7:)sh_s} ${status_str}")
    (( shown++ ))
  done

  if (( ! shown )); then
    _qlib_cli_info qpeek "no habits recorded for '${filter_raw}'"
    return 0
  fi
  print -r -- "${c[bold]}${(r:16:):-"Context"} ${(r:12:):-"Handler"} ${(r:7:):-"Tier"} ${(r:7:):-"Score"} ${(r:7:):-"Streak"} ${(r:7:):-"Share"} Status${c[reset]}"
  print -r -- "${c[dim]}${(l:70::─:)}${c[reset]}"
  print -rl -- "${out_lines[@]}"
  return 0
}

# ==============================================================================
# Zero-Flicker Pill Picker UI (Original Colorful Pill Aesthetic + DEC Mode 2026)
# ==============================================================================

# Generates a shuffled color-index array (values 1..6) for $1 options into caller's
# 'opt_colors' array — matching the original vibrant per-option palette.
__qpeek_assign_colors() {
  emulate -L zsh
  local -i count=$1
  local -a pool=(1 2 3 4 5 6) shuffled=()
  local -i r
  while (( $#pool > 0 )); do
    r=$(( RANDOM % $#pool + 1 ))
    shuffled+=(${pool[r]})
    pool[r]=()
    pool=("${(@)pool}")
  done

  opt_colors=()
  local -i i idx
  for (( i = 1; i <= count; i++ )); do
    idx=$(( (i - 1) % $#shuffled + 1 ))
    opt_colors[i]=${shuffled[idx]}
  done
}

# Renders the pill row in the classic colorful-pill aesthetic, horizontally
# windowed around $active_idx only if total width exceeds $max_cols. Sets REPLY.
__qpeek_build_pill_row() {
  emulate -L zsh
  local -i active_idx=$1 max_cols=$2 avail_count=$3
  local pinned_lbl="$4"
  shift 4
  local -a all_opts=("$@")

  local esc=$'\e' reset=$'\e[0m' bold=$'\e[1m'
  local -a pills=() pill_w=()
  local -i i total=${#all_opts} col_idx
  local opt lbl txt rendered star=""

  for (( i = 1; i <= total; i++ )); do
    opt="${all_opts[i]}"
    lbl="${opt%%:*}"
    col_idx=${opt_colors[i]:-6}

    if (( i <= avail_count )); then
      star=""
      [[ "$lbl" == "$pinned_lbl" ]] && star=" ★"
      txt=" ${lbl}${star} "
      if (( i == active_idx )); then
        # Active: colored background (1-6), black text (0), bold
        rendered="${esc}[48;5;${col_idx}m${esc}[38;5;0m${bold}${txt}${reset}"
      else
        # Inactive available: gray background (236), colored text (1-6)
        rendered="${esc}[48;5;236m${esc}[38;5;${col_idx}m${txt}${reset}"
      fi
    else
      # Unavailable: same sleek gray pill, colored '× label' text
      txt=" × ${lbl} "
      rendered="${esc}[48;5;236m${esc}[38;5;${col_idx}m${txt}${reset}"
    fi
    pills+=("$rendered")
    pill_w+=(${#txt})
  done

  local -i total_w=0
  for (( i = 1; i <= total; i++ )); do
    (( total_w += pill_w[i] + 1 ))
  done

  local line=""
  if (( total_w <= max_cols )); then
    for (( i = 1; i <= total; i++ )); do
      line+="${pills[i]} "
    done
  else
    # Narrow terminal: window pills around active_idx with ‹ / › indicators
    local -i budget=$(( max_cols - 6 ))
    (( budget < 12 )) && budget=12
    local -i lo=$active_idx hi=$active_idx cur_w=${pill_w[active_idx]}
    while true; do
      local -i grew=0
      if (( lo > 1 && cur_w + pill_w[lo - 1] + 1 <= budget )); then
        (( lo-- )); (( cur_w += pill_w[lo] + 1 )); grew=1
      fi
      if (( hi < total && cur_w + pill_w[hi + 1] + 1 <= budget )); then
        (( hi++ )); (( cur_w += pill_w[hi] + 1 )); grew=1
      fi
      (( ! grew )) && break
    done
    (( lo > 1 )) && line+="${esc}[38;5;245m‹${reset} "
    for (( i = lo; i <= hi; i++ )); do
      line+="${pills[i]} "
    done
    (( hi < total )) && line+="${esc}[38;5;245m›${reset}"
  fi

  REPLY="$line"
}

# Reads 1 raw byte from $1 (with optional float timeout $2) into REPLY without
# letting Zsh's `read -s -k` clobber `stty -isig`.
__qpeek_read_byte() {
  local -i fd=$1
  local timeout="${2:-}"
  REPLY=""
  if (( $+builtins[sysread] )); then
    if [[ -n "$timeout" ]]; then
      sysread -i $fd -s 1 -t "$timeout" REPLY 2>/dev/null
    else
      sysread -i $fd -s 1 REPLY 2>/dev/null
    fi
  else
    if [[ -n "$timeout" ]]; then
      read -r -u $fd -t "$timeout" -k 1 REPLY
    else
      read -r -u $fd -k 1 REPLY
    fi
  fi
}

# Reads a single logical key from $tty_fd (with optional float timeout $2).
# Sets REPLY to: LEFT, RIGHT, TAB, STAB, ENTER, ESC, BACKSPACE, INT, EOF, TIMEOUT, or raw char.
__qpeek_read_key() {
  emulate -L zsh
  zmodload -F zsh/system b:sysread 2>/dev/null
  local -i fd=$1
  local timeout="${2:-}"
  local key="" c2="" c3=""

  if ! __qpeek_read_byte $fd "$timeout"; then
    if [[ -n "$timeout" ]]; then
      REPLY="TIMEOUT"
    else
      REPLY="EOF"
    fi
    return 1
  fi
  key="$REPLY"

  case "$key" in
    $'\e')
      if ! __qpeek_read_byte $fd 0.02; then
        REPLY="ESC"
        return 0
      fi
      c2="$REPLY"
      if [[ "$c2" == "[" ]]; then
        local seq=""
        while __qpeek_read_byte $fd 0.02; do
          c3="$REPLY"
          seq+="$c3"
          [[ "$c3" == [@-~] ]] && break
        done
        case "$seq" in
          M)
            # X10 mouse event (\e[M<btn><x><y>): consume 3 coordinate bytes
            __qpeek_read_byte $fd 0.02
            __qpeek_read_byte $fd 0.02
            __qpeek_read_byte $fd 0.02
            REPLY="OTHER"
            ;;
          *D) REPLY="LEFT" ;;
          *C) REPLY="RIGHT" ;;
          Z)  REPLY="STAB" ;;
          *)  REPLY="OTHER" ;;
        esac
      elif [[ "$c2" == "O" ]]; then
        __qpeek_read_byte $fd 0.02 && c3="$REPLY"
        case "$c3" in
          D) REPLY="LEFT" ;;
          C) REPLY="RIGHT" ;;
          *) REPLY="OTHER" ;;
        esac
      else
        REPLY="OTHER"
      fi
      ;;
    $'\n'|$'\r') REPLY="ENTER" ;;
    $'\t')       REPLY="TAB" ;;
    $'\x7f'|$'\b') REPLY="BACKSPACE" ;;
    $'\x03')     REPLY="INT" ;;
    $'\x04')     REPLY="EOF" ;;
    *)           REPLY="$key" ;;
  esac
  return 0
}

# Interactive zero-flicker pill picker.
# Sets caller's: qpeek_picked_opt (selected "label:cmd"), qpeek_picker_action ("run"|"abort")
__qpeek_picker_ui() {
  emulate -L zsh
  setopt local_traps
  zmodload -F zsh/datetime p:EPOCHREALTIME 2>/dev/null

  local file="$1" ctx="$2" ext_disp="$3" meta_size="$4"
  local -i do_countdown=$5 avail_count=$6
  local pinned_lbl="$7"
  local -i always_ask=$8
  shift 8
  local -a all_opts=("$@")

  local tty_fd
  exec {tty_fd}<>/dev/tty 2>/dev/null || {
    qpeek_picked_opt="${all_opts[1]}"
    qpeek_picker_action="run"
    return 0
  }

  local -A c
  _qlib_ansi_palette c $tty_fd

  local old_stty=""
  old_stty="$(stty -g <&$tty_fd 2>/dev/null)" || {
    exec {tty_fd}<&-
    qpeek_picked_opt="${all_opts[1]}"
    qpeek_picker_action="run"
    return 0
  }
  stty -echo -icanon -isig min 1 time 0 <&$tty_fd 2>/dev/null

  local LC_NUMERIC=C
  local -i current=1 show_help=0 prev_rows=0 aborted=0
  local -i countdown=$do_countdown
  local -F deadline=0.0
  (( countdown )) && (( deadline = EPOCHREALTIME + QPEEK_AUTO_EXEC_TIMEOUT ))

  local -i dirty_all=1 dirty_footer=1
  local toast=""
  local -F toast_until=0.0
  local -a opt_colors=()
  __qpeek_assign_colors $#all_opts

  local -i cols=80
  local sz_probe=""
  sz_probe="$(stty size <&$tty_fd 2>/dev/null)" || true
  if [[ "$sz_probe" == <->\ <-> ]]; then cols=${sz_probe##* }; else cols=${COLUMNS:-80}; fi

  trap 'aborted=130; REPLY="INT"; return 1' INT TERM HUP
  trap 'sz_probe="$(stty size <&$tty_fd 2>/dev/null)" || true; [[ "$sz_probe" == <->\ <-> ]] && cols=${sz_probe##* }; dirty_all=1' WINCH

  qpeek_picked_opt=""
  qpeek_picker_action="abort"

  local esc=$'\e' reset=$'\e[0m'
  local REPLY frame pill_str footer_str cur_opt cur_lbl cur_tier rem_s="" k=""
  local -a rows=()
  local -F rem=0.0 slice=0.1
  local -i cur_rows i extra num

  {
    builtin print -rn -u $tty_fd -- "${_QLIB_ANSI_HIDE_CURSOR}"

    while (( ! aborted )); do
      (( cols < 30 )) && cols=30

      cur_opt="${all_opts[current]}"
      cur_lbl="${cur_opt%%:*}"
      __qpeek_tier "$cur_lbl"; cur_tier="$REPLY"

      if (( toast_until > 0.0 && EPOCHREALTIME >= toast_until )); then
        toast=""
        toast_until=0.0
        dirty_footer=1
      fi

      # Build footer string (original clean minimal style — numeric timer only, no bar)
      if [[ -n "$toast" ]]; then
        footer_str="${toast}"
      elif (( countdown )); then
        rem=$(( deadline - EPOCHREALTIME ))
        (( rem < 0.0 )) && rem=0.0
        printf -v rem_s '%.1f' "$rem"
        footer_str="${esc}[38;5;245mAuto-executing in ${rem_s}s...${reset}"
      elif (( always_ask )); then
        footer_str="${esc}[38;5;245malways-ask${reset}"
      elif [[ "$cur_tier" == "exec" ]]; then
        footer_str="${esc}[38;5;245mexecutes code (Enter to run)${reset}"
      elif [[ "$cur_tier" == "mutate" ]]; then
        footer_str="${esc}[38;5;245mmodifies disk (Enter to run)${reset}"
      else
        footer_str=""
      fi

      if (( dirty_all )); then
        # Classic layout: blank line, colorful pill row, blank line, status/timer line
        __qpeek_build_pill_row $current $cols $avail_count "$pinned_lbl" "${all_opts[@]}"
        pill_str="$REPLY"

        rows=("" "$pill_str" "" "$footer_str")
        if (( show_help )); then
          local pin_lbl="always use ${cur_lbl}"
          [[ "$pinned_lbl" == "$cur_lbl" ]] && pin_lbl="unpin ${cur_lbl}"
          local ask_lbl="always ask for ${ext_disp}"
          (( always_ask )) && ask_lbl="allow auto-open for ${ext_disp}"
          rows+=(
            "${c[dim]}←/→ select · Enter open · p ${pin_lbl} · a ${ask_lbl} · x reset habit · q quit${reset}"
          )
        fi

        cur_rows=${#rows}
        frame="${_QLIB_ANSI_BSU}${_QLIB_ANSI_NO_WRAP}"
        if (( prev_rows == 0 )); then
          for (( i = 1; i <= cur_rows; i++ )); do
            frame+=$'\r'"${rows[i]}${_QLIB_ANSI_CLEAR_EOL}"
            (( i < cur_rows )) && frame+=$'\n'
          done
        else
          (( prev_rows > 1 )) && frame+=$'\e['$(( prev_rows - 1 ))'A'
          for (( i = 1; i <= cur_rows; i++ )); do
            frame+=$'\r'"${rows[i]}${_QLIB_ANSI_CLEAR_EOL}"
            (( i < cur_rows )) && frame+=$'\n'
          done
          if (( prev_rows > cur_rows )); then
            extra=$(( prev_rows - cur_rows ))
            for (( i = 1; i <= extra; i++ )); do
              frame+=$'\n\r'"${_QLIB_ANSI_CLEAR_EOL}"
            done
            frame+=$'\e['"${extra}A"
          fi
        fi
        frame+="${_QLIB_ANSI_WRAP}${_QLIB_ANSI_ESU}"
        builtin print -rn -u $tty_fd -- "$frame"

        prev_rows=$cur_rows
        dirty_all=0
        dirty_footer=0
      elif (( dirty_footer )); then
        # Differential update: ONLY rewrite the timer/footer line! Pill row untouched!
        if (( show_help )); then
          frame="${_QLIB_ANSI_BSU}${_QLIB_ANSI_NO_WRAP}"$'\e[1A\r'"${footer_str}${_QLIB_ANSI_CLEAR_EOL}"$'\e[1B'"${_QLIB_ANSI_WRAP}${_QLIB_ANSI_ESU}"
        else
          frame="${_QLIB_ANSI_BSU}${_QLIB_ANSI_NO_WRAP}"$'\r'"${footer_str}${_QLIB_ANSI_CLEAR_EOL}${_QLIB_ANSI_WRAP}${_QLIB_ANSI_ESU}"
        fi
        builtin print -rn -u $tty_fd -- "$frame"
        dirty_footer=0
      fi

      # Wait for key or next 0.1s countdown tick
      k=""
      if (( countdown )); then
        rem=$(( deadline - EPOCHREALTIME ))
        if (( rem <= 0.0 )); then
          qpeek_picked_opt="${all_opts[current]}"
          qpeek_picker_action="run"
          break
        fi
        slice=0.1
        (( rem < slice )) && slice=$rem
        if ! __qpeek_read_key $tty_fd "$slice"; then
          dirty_footer=1
          continue
        fi
        k="$REPLY"
        countdown=0
        dirty_footer=1
      else
        if [[ -n "$toast" ]]; then
          if ! __qpeek_read_key $tty_fd 0.2; then
            continue
          fi
          k="$REPLY"
        else
          __qpeek_read_key $tty_fd
          k="$REPLY"
        fi
      fi

      case "$k" in
        LEFT|h|H|STAB)
          (( current = current == 1 ? avail_count : current - 1 ))
          dirty_all=1
          ;;
        RIGHT|l|L|TAB)
          (( current = current == avail_count ? 1 : current + 1 ))
          dirty_all=1
          ;;
        [1-9])
          num=$k
          if (( num <= avail_count )); then
            current=$num
            qpeek_picked_opt="${all_opts[current]}"
            qpeek_picker_action="run"
            break
          fi
          ;;
        ENTER)
          qpeek_picked_opt="${all_opts[current]}"
          qpeek_picker_action="run"
          break
          ;;
        ' ')
          # Safety: Space never runs exec/mutate handlers (footer says "Enter to run")
          if [[ "$cur_tier" != "exec" && "$cur_tier" != "mutate" ]]; then
            qpeek_picked_opt="${all_opts[current]}"
            qpeek_picker_action="run"
            break
          fi
          dirty_footer=1
          ;;
        p|P)
          if [[ "$pinned_lbl" == "$cur_lbl" ]]; then
            __qpeek_habit_mutate unpin "$ctx"
            pinned_lbl=""
            toast="${c[green]}${c[ok]}${c[reset]} unpinned ${cur_lbl} for ${ctx}"
          else
            __qpeek_habit_mutate pin "$ctx" "$cur_lbl"
            pinned_lbl="$cur_lbl"
            always_ask=0
            toast="${c[magenta]}${c[star]}${c[reset]} pinned ${cur_lbl} for ${ctx}"
          fi
          (( toast_until = EPOCHREALTIME + 1.5 ))
          dirty_all=1
          ;;
        a|A)
          __qpeek_habit_mutate ask "$ctx"
          if [[ "$REPLY" == "on" ]]; then
            always_ask=1
            toast="${c[yellow]}${c[ok]}${c[reset]} always-ask enabled for ${ctx}"
          else
            always_ask=0
            toast="${c[green]}${c[ok]}${c[reset]} always-ask disabled for ${ctx}"
          fi
          (( toast_until = EPOCHREALTIME + 1.5 ))
          dirty_all=1
          ;;
        x|X|BACKSPACE)
          __qpeek_habit_mutate forget "$ctx"
          pinned_lbl=""
          always_ask=0
          toast="${c[green]}${c[ok]}${c[reset]} forgot learned habits for ${ctx}"
          (( toast_until = EPOCHREALTIME + 1.5 ))
          dirty_all=1
          ;;
        '?')
          (( show_help = ! show_help ))
          dirty_all=1
          ;;
        q|Q|ESC|EOF|INT)
          qpeek_picker_action="abort"
          [[ "$k" == "INT" ]] && aborted=130
          break
          ;;
      esac
    done
  } always {
    # Cleanly erase all UI rows and restore cursor & TTY state on every exit path
    local clear_seq="${_QLIB_ANSI_BSU}"
    if (( prev_rows > 0 )); then
      (( prev_rows > 1 )) && clear_seq+=$'\e['$(( prev_rows - 1 ))'A'
      for (( i = 1; i <= prev_rows; i++ )); do
        clear_seq+=$'\r'"${_QLIB_ANSI_CLEAR_EOL}"
        (( i < prev_rows )) && clear_seq+=$'\n'
      done
      (( prev_rows > 1 )) && clear_seq+=$'\e['$(( prev_rows - 1 ))'A'
    fi
    clear_seq+=$'\r'"${_QLIB_ANSI_SGR[reset]}${_QLIB_ANSI_WRAP}${_QLIB_ANSI_SHOW_CURSOR}${_QLIB_ANSI_ESU}"
    builtin print -rn -u $tty_fd -- "$clear_seq"
    [[ -n "$old_stty" ]] && stty "$old_stty" <&$tty_fd 2>/dev/null
    exec {tty_fd}<&-
  }

  (( aborted )) && return 130
  [[ "$qpeek_picker_action" == "run" ]]
}

# ==============================================================================
# Post-Execution Interactive Bottom Bar (After Tier-1 Immediate Pure Auto-Pick)
# ==============================================================================
# Returns action in caller's:
#   qpeek_post_action = "done" | "pick" | "rerun" | "switch:<idx>"
__qpeek_post_bar() {
  emulate -L zsh
  setopt local_traps
  zmodload -F zsh/datetime p:EPOCHREALTIME 2>/dev/null

  qpeek_post_action="done"
  (( QPEEK_POST_BAR_TIMEOUT <= 0.0 )) && return 0
  [[ -t 0 && -t 1 && -r /dev/tty ]] || return 0

  local file="$1" ctx="$2" ext_disp="$3" used_lbl="$4" pinned_lbl="$5"
  local -i always_ask=$6
  shift 6
  local -a avail=("$@")
  local -i avail_count=${#avail}

  local tty_fd
  exec {tty_fd}<>/dev/tty 2>/dev/null || return 0

  local -A c
  _qlib_ansi_palette c $tty_fd

  local old_stty=""
  old_stty="$(stty -g <&$tty_fd 2>/dev/null)" || { exec {tty_fd}<&-; return 0; }
  stty -echo -icanon -isig min 1 time 0 <&$tty_fd 2>/dev/null

  local LC_NUMERIC=C
  local -i stage=1 aborted=0 paused=0 moved=0 prev_rows=0 cur_rows=0
  local -i current=1 i col_idx num=0 extra=0
  local -i limit=$avail_count
  local -F deadline=$(( EPOCHREALTIME + QPEEK_POST_BAR_TIMEOUT )) rem=0.0 slice=0.1
  local toast="" rem_s="" k="" lbl="" star="" pill_bar="" cur_lbl=""
  local pin_desc="" hint_str="" ctx_disp="$ext_disp"
  [[ "$ctx" == ext:* ]] && ctx_disp=".${ext_disp}"
  local esc=$'\e' reset=$'\e[0m' bold=$'\e[1m'
  local REPLY frame
  local -a rows=() opt_colors=()

  local -i cols=80
  local sz_probe=""
  sz_probe="$(stty size <&$tty_fd 2>/dev/null)" || true
  if [[ "$sz_probe" == <->\ <-> ]]; then cols=${sz_probe##* }; else cols=${COLUMNS:-80}; fi

  for (( i = 1; i <= avail_count; i++ )); do
    if [[ "${avail[i]%%:*}" == "$used_lbl" ]]; then
      current=$i
      break
    fi
  done

  __qpeek_assign_colors $avail_count

  trap 'aborted=1; REPLY="INT"; return 1' INT TERM HUP
  trap 'sz_probe="$(stty size <&$tty_fd 2>/dev/null)" || true; [[ "$sz_probe" == <->\ <-> ]] && cols=${sz_probe##* }' WINCH

  {
    builtin print -rn -u $tty_fd -- "${_QLIB_ANSI_HIDE_CURSOR}"

    while (( ! aborted )); do
      if [[ -n "$toast" ]]; then
        frame="${_QLIB_ANSI_BSU}${_QLIB_ANSI_NO_WRAP}"
        (( prev_rows > 1 )) && frame+=$'\e['$(( prev_rows - 1 ))'A'
        frame+=$'\r'"${toast}${_QLIB_ANSI_CLEAR_EOL}"
        if (( prev_rows > 1 )); then
          extra=$(( prev_rows - 1 ))
          for (( i = 1; i <= extra; i++ )); do
            frame+=$'\n\r'"${_QLIB_ANSI_CLEAR_EOL}"
          done
          frame+=$'\e['"${extra}A"
        fi
        frame+="${_QLIB_ANSI_WRAP}${_QLIB_ANSI_ESU}"
        builtin print -rn -u $tty_fd -- "$frame"
        prev_rows=1
        __qpeek_read_key $tty_fd 0.85 >/dev/null 2>&1
        break
      fi

      # Build horizontally-windowed pill row across ALL available handlers (no OOB on >6)
      cur_lbl="${avail[current]%%:*}"
      local -i pill_budget=$(( cols - 38 ))
      (( pill_budget < 20 )) && pill_budget=20
      __qpeek_build_pill_row $current $pill_budget $avail_count "$pinned_lbl" "${avail[@]}"
      pill_bar="$REPLY"

      if (( stage == 1 )); then
        if (( ! paused )); then
          rem=$(( deadline - EPOCHREALTIME ))
          (( rem <= 0.0 )) && break
          printf -v rem_s '%.1f' "$rem"
          hint_str="${esc}[38;5;245m←/→ switch · Space more · ${rem_s}s${reset}"
        elif [[ "$cur_lbl" != "$used_lbl" ]]; then
          hint_str="${esc}[38;5;245mEnter open · Space more · esc close${reset}"
        else
          hint_str="${esc}[38;5;245m←/→ switch · Space more · esc close${reset}"
        fi
        rows=("${pill_bar}${hint_str}")
      else
        if [[ "$pinned_lbl" == "$cur_lbl" ]]; then
          pin_desc="unpin"
        else
          pin_desc="pin"
        fi
        local dim_k="${esc}[38;5;245m"
        hint_str="${bold}${c[magenta]}[p]${reset}${dim_k} ${pin_desc}  ${bold}${c[yellow]}[a]${reset}${dim_k} ask  ${bold}${c[red]}[x]${reset}${dim_k} reset  ${bold}${c[cyan]}[r]${reset}${dim_k} rerun  ${bold}${c[blue]}[esc]${reset}${dim_k} close${reset}"
        rows=("${pill_bar}${hint_str}")
      fi

      cur_rows=${#rows}
      frame="${_QLIB_ANSI_BSU}${_QLIB_ANSI_NO_WRAP}"
      if (( prev_rows == 0 )); then
        for (( i = 1; i <= cur_rows; i++ )); do
          frame+=$'\r'"${rows[i]}${_QLIB_ANSI_CLEAR_EOL}"
          (( i < cur_rows )) && frame+=$'\n'
        done
      else
        (( prev_rows > 1 )) && frame+=$'\e['$(( prev_rows - 1 ))'A'
        for (( i = 1; i <= cur_rows; i++ )); do
          frame+=$'\r'"${rows[i]}${_QLIB_ANSI_CLEAR_EOL}"
          (( i < cur_rows )) && frame+=$'\n'
        done
        if (( prev_rows > cur_rows )); then
          extra=$(( prev_rows - cur_rows ))
          for (( i = 1; i <= extra; i++ )); do
            frame+=$'\n\r'"${_QLIB_ANSI_CLEAR_EOL}"
          done
          frame+=$'\e['"${extra}A"
        fi
      fi
      frame+="${_QLIB_ANSI_WRAP}${_QLIB_ANSI_ESU}"
      builtin print -rn -u $tty_fd -- "$frame"
      prev_rows=$cur_rows

      k=""
      if (( stage == 1 && ! paused )); then
        rem=$(( deadline - EPOCHREALTIME ))
        (( rem <= 0.0 )) && break
        slice=0.1
        (( rem < slice )) && slice=$rem
        if ! __qpeek_read_key $tty_fd "$slice"; then
          continue
        fi
        k="$REPLY"
      else
        if ! __qpeek_read_key $tty_fd; then
          break
        fi
        k="$REPLY"
      fi

      # Arrow keys & Tab move between handlers in BOTH Stage 1 and Stage 2!
      case "$k" in
        LEFT|STAB)
          (( current = current <= 1 ? limit : current - 1 ))
          paused=1; moved=1
          continue
          ;;
        RIGHT|TAB)
          (( current = current >= limit ? 1 : current + 1 ))
          paused=1; moved=1
          continue
          ;;
      esac

      if (( stage == 1 )); then
        case "$k" in
          [1-9])
            num=$k
            if (( num <= avail_count )); then
              qpeek_post_action="switch:${num}"
              break
            fi
            ;;
          ' '|'?')
            stage=2; paused=1
            ;;
          BACKSPACE)
            __qpeek_habit_mutate forget "$ctx"
            toast="${c[green]}${c[ok]}${c[reset]} reset learned habits for ${ctx_disp}"
            ;;
          ENTER)
            if [[ "$cur_lbl" != "$used_lbl" ]]; then
              qpeek_post_action="switch:${current}"
            elif (( moved )); then
              qpeek_post_action="rerun"
            fi
            break
            ;;
          ESC|EOF|INT)
            break
            ;;
          OTHER)
            ;;
          *)
            if (( paused )); then
              # Once user started interacting with arrows, allow h/l/p/a/x/r/q directly
              case "$k" in
                h|H) (( current = current <= 1 ? limit : current - 1 )); moved=1 ;;
                l|L) (( current = current >= limit ? 1 : current + 1 )); moved=1 ;;
                p|P)
                  if [[ "$pinned_lbl" == "$cur_lbl" ]]; then
                    __qpeek_habit_mutate unpin "$ctx"
                    toast="${c[green]}${c[ok]}${c[reset]} unpinned ${cur_lbl} for ${ctx_disp}"
                  else
                    __qpeek_habit_mutate pin "$ctx" "$cur_lbl"
                    toast="${c[magenta]}${c[star]}${c[reset]} pinned ${cur_lbl} for ${ctx_disp}"
                  fi
                  ;;
                a|A)
                  __qpeek_habit_mutate ask "$ctx"
                  if [[ "$REPLY" == "on" ]]; then
                    toast="${c[yellow]}${c[ok]}${c[reset]} will always ask before opening ${ctx_disp}"
                  else
                    toast="${c[green]}${c[ok]}${c[reset]} auto-open re-enabled for ${ctx_disp}"
                  fi
                  ;;
                x|X)
                  __qpeek_habit_mutate forget "$ctx"
                  toast="${c[green]}${c[ok]}${c[reset]} reset learned habits for ${ctx_disp}"
                  ;;
                r|R)
                  if [[ "$cur_lbl" != "$used_lbl" ]]; then
                    qpeek_post_action="switch:${current}"
                  else
                    qpeek_post_action="rerun"
                  fi
                  break
                  ;;
                q|Q) break ;;
              esac
            elif [[ "$k" == [!-~] && -o interactive && -o zle ]]; then
              # Untouched auto-dismiss bar: seed printable next-command char into ZLE!
              print -rz -- "$k" 2>/dev/null
              break
            elif (( ${#k} == 1 )); then
              break
            fi
            ;;
        esac
      else
        case "$k" in
          h|H)
            (( current = current <= 1 ? limit : current - 1 ))
            moved=1
            ;;
          l|L)
            (( current = current >= limit ? 1 : current + 1 ))
            moved=1
            ;;
          [1-9])
            num=$k
            if (( num <= avail_count )); then
              qpeek_post_action="switch:${num}"
              break
            fi
            ;;
          ENTER)
            if [[ "$cur_lbl" != "$used_lbl" ]]; then
              qpeek_post_action="switch:${current}"
            else
              qpeek_post_action="rerun"
            fi
            break
            ;;
          p|P)
            if [[ "$pinned_lbl" == "$cur_lbl" ]]; then
              __qpeek_habit_mutate unpin "$ctx"
              toast="${c[green]}${c[ok]}${c[reset]} unpinned ${cur_lbl} for ${ctx_disp}"
            else
              __qpeek_habit_mutate pin "$ctx" "$cur_lbl"
              toast="${c[magenta]}${c[star]}${c[reset]} pinned ${cur_lbl} for ${ctx_disp}"
            fi
            ;;
          a|A)
            __qpeek_habit_mutate ask "$ctx"
            if [[ "$REPLY" == "on" ]]; then
              toast="${c[yellow]}${c[ok]}${c[reset]} will always ask before opening ${ctx_disp}"
            else
              toast="${c[green]}${c[ok]}${c[reset]} auto-open re-enabled for ${ctx_disp}"
            fi
            ;;
          x|X|BACKSPACE)
            __qpeek_habit_mutate forget "$ctx"
            toast="${c[green]}${c[ok]}${c[reset]} reset learned habits for ${ctx_disp}"
            ;;
          r|R)
            if [[ "$cur_lbl" != "$used_lbl" ]]; then
              qpeek_post_action="switch:${current}"
            else
              qpeek_post_action="rerun"
            fi
            break
            ;;
          ' ')
            stage=1
            ;;
          q|Q|ESC|EOF|INT)
            break
            ;;
        esac
      fi
    done
  } always {
    local clear_seq="${_QLIB_ANSI_BSU}"
    if (( prev_rows > 0 )); then
      (( prev_rows > 1 )) && clear_seq+=$'\e['$(( prev_rows - 1 ))'A'
      for (( i = 1; i <= prev_rows; i++ )); do
        clear_seq+=$'\r'"${_QLIB_ANSI_CLEAR_EOL}"
        (( i < prev_rows )) && clear_seq+=$'\n'
      done
      (( prev_rows > 1 )) && clear_seq+=$'\e['$(( prev_rows - 1 ))'A'
    fi
    clear_seq+=$'\r'"${_QLIB_ANSI_SGR[reset]}${_QLIB_ANSI_WRAP}${_QLIB_ANSI_SHOW_CURSOR}${_QLIB_ANSI_ESU}"
    builtin print -rn -u $tty_fd -- "$clear_seq"
    [[ -n "$old_stty" ]] && stty "$old_stty" <&$tty_fd 2>/dev/null
    exec {tty_fd}<&-
  }
}

# ==============================================================================
# Safe Execution Dispatch & Built-in Handlers
# ==============================================================================

__qpeek_find_pop_helper() {
  if [[ -n "${QLS_TMUX_HELPER:-}" && -x "$QLS_TMUX_HELPER" ]]; then
    REPLY="$QLS_TMUX_HELPER"
    return 0
  fi
  local cand=""
  for cand in \
    "$HOME/dotfiles/custom/modules/public/qutility/qls.private/scripts/tmux-peek.zsh" \
    "${MODULES_DIR:-}/public/qutility/qls.private/scripts/tmux-peek.zsh" \
    "$HOME/dotfiles/custom/modules/public/qutility/qls/scripts/tmux-peek.zsh"
  do
    if [[ -n "$cand" && -x "$cand" ]]; then
      REPLY="$cand"
      return 0
    fi
  done
  REPLY=""
  return 1
}

__qpeek_exec_pop() {
  emulate -L zsh
  local opt="$1" file="$2"
  shift 2
  local lbl="${opt%%:*}"
  typeset -g QPEEK_LAST_HANDLER="$lbl"

  # Detached GUI apps don't need a floating terminal pane; run directly
  if [[ "$lbl" == (open|iina|vlc|code) ]]; then
    __qpeek_exec_handler "$opt" "$file" "$@"
    return $?
  fi

  local REPLY="" helper="" qls_bin=""
  if ! __qpeek_find_pop_helper; then
    __qpeek_exec_handler "$opt" "$file" "$@"
    return $?
  fi
  helper="$REPLY"
  if (( $+functions[__qls_ensure_bin] )) && __qls_ensure_bin 0; then
    qls_bin="$REPLY"
  fi

  local abs_file="${file:a}"

  if [[ -n "${TMUX:-}" ]] && (( $+commands[tmux] )); then
    local -i win_w=120 win_h=36 cell_w=0 cell_h=0
    local dim=""
    dim="$(tmux display-message -p '#{window_width} #{window_height} #{window_cell_width} #{window_cell_height}' 2>/dev/null)" || true
    local -a dparts=(${=dim})
    if (( ${#dparts} >= 2 )) && [[ "${dparts[1]}" == <-> && "${dparts[2]}" == <-> ]]; then
      (( dparts[1] >= 20 && dparts[2] >= 10 )) && { win_w=${dparts[1]}; win_h=${dparts[2]}; }
      if (( ${#dparts} >= 4 )) && [[ "${dparts[3]}" == <-> && "${dparts[4]}" == <-> ]]; then
        cell_w=${dparts[3]}
        cell_h=${dparts[4]}
      fi
    fi

    local -i fw=0 fh=0 fx=1 fy=1
    local geom=""
    if [[ -n "$qls_bin" ]]; then
      geom="$("$qls_bin" --popup-geom "$abs_file" "$lbl" "$win_w" "$win_h" "$cell_w" "$cell_h" 2>/dev/null)" || true
    fi
    local -a gparts=(${=geom})
    if (( ${#gparts} == 4 )); then
      fw=${gparts[1]}; fh=${gparts[2]}; fx=${gparts[3]}; fy=${gparts[4]}
    else
      fw=$(( (win_w * 84) / 100 )); (( fw > 128 )) && fw=128
      fh=$(( (win_h * 84) / 100 ))
      (( fw < 40 )) && fw=$(( win_w > 4 ? win_w - 4 : win_w ))
      (( fh < 12 )) && fh=$(( win_h > 4 ? win_h - 4 : win_h ))
      (( fw > win_w - 2 )) && fw=$(( win_w - 2 ))
      (( fh > win_h - 2 )) && fh=$(( win_h - 2 ))
      fx=$(( (win_w - fw) / 2 )); (( fx < 1 )) && fx=1
      fy=$(( (win_h - fh) / 2 )); (( fy < 1 )) && fy=1
    fi

    local -a env_args=(-e "QPEEK_NO_RECORD=1" -e "PATH=${PATH}")
    [[ -n "$qls_bin" ]]          && env_args+=(-e "QLS_BIN=${qls_bin}")
    [[ -n "${EDITOR:-}" ]]       && env_args+=(-e "EDITOR=${EDITOR}")
    [[ -n "${VISUAL:-}" ]]       && env_args+=(-e "VISUAL=${VISUAL}")
    [[ -n "${XDG_STATE_HOME:-}" ]] && env_args+=(-e "XDG_STATE_HOME=${XDG_STATE_HOME}")
    [[ -n "${XDG_CACHE_HOME:-}" ]] && env_args+=(-e "XDG_CACHE_HOME=${XDG_CACHE_HOME}")
    [[ -n "${QUTIL_ASCII:-}" ]]  && env_args+=(-e "QUTIL_ASCII=${QUTIL_ASCII}")

    tmux new-pane -x "$fw" -y "$fh" -X "$fx" -Y "$fy" -c "$PWD" "${env_args[@]}" \
      -- "$helper" "$lbl" "$abs_file" 2>/dev/null \
    || tmux display-popup -E -w "$fw" -h "$fh" -d "$PWD" "${env_args[@]}" \
      -- "$helper" "$lbl" "$abs_file"
    return $?
  fi

  # Outside tmux: fall back cleanly to normal inline qpeek behavior
  __qpeek_exec_handler "$opt" "$file" "$@"
}

__qpeek_exec_handler() {
  emulate -L zsh
  local opt="$1" file="$2"
  shift 2
  local lbl="${opt%%:*}"
  local cmd="${opt#*:}"
  typeset -g QPEEK_LAST_HANDLER="$lbl"

  local -i pad=0 rc=0
  if __qpeek_should_pad_output "$lbl"; then
    pad=1
    builtin print -r -- ""
  fi

  # On local Ghostty/Kitty (especially inside tmux), use qls's 1-packet zero-flash
  # Kitty Graphics inline renderer instead of chafa's ~1,700 chunked passthrough packets.
  if [[ "$cmd" == "chafa" && $# -eq 0 && -t 1 && -z "${SSH_CONNECTION:-}${SSH_TTY:-}" ]] && \
     [[ -n "${GHOSTTY_RESOURCES_DIR:-}" || "${TERM_PROGRAM:-}" == "ghostty" || "${TERM:-}" == *ghostty* || -n "${KITTY_WINDOW_ID:-}" || "${TERM:-}" == *kitty* ]]; then
    local REPLY=""
    if (( $+functions[__qls_ensure_bin] )) && __qls_ensure_bin 0; then
      if "$REPLY" --kitty-inline "$file"; then
        (( pad )) && builtin print -r -- ""
        return 0
      fi
    fi
  fi

  # Direct argv invocation — never eval raw filenames or arguments
  local safe_file="$file"
  [[ "$safe_file" == -* ]] && safe_file="./$safe_file"

  case "$cmd" in
    _qpeek_handler_*)
      "$cmd" "$file" "$@"
      rc=$?
      ;;
    bat|cat|less|glow|chafa|viu|timg|tree|hexyl|xxd|lnav|multitail|code|jless|fx|yq|vd|yazi|mpv|w3m|lynx|elinks)
      "$cmd" "$@" -- "$file"
      rc=$?
      ;;
    bash|zsh|python3)
      "$cmd" -- "$safe_file" "$@"
      rc=$?
      ;;
    *)
      "$cmd" "$safe_file" "$@"
      rc=$?
      ;;
  esac

  if (( pad )); then
    # Ensure a genuine empty line even when `cat` prints a file without a trailing newline
    if [[ "$cmd" == "cat" && -f "$file" && -s "$file" ]]; then
      local _last_ch=""
      _last_ch="$(tail -c 1 -- "$file" 2>/dev/null; builtin print -n -- x)"
      [[ "$_last_ch" != $'\nx' ]] && builtin print -r -- ""
    fi
    builtin print -r -- ""
  fi
  return $rc
}

_qpeek_handler_editor() {
  emulate -L zsh
  local file="$1"; shift
  local ed="${EDITOR:-${VISUAL:-vi}}"
  local -a _qpeek_cmd_env=() _qpeek_cmd_argv=()
  if ! __qpeek_parse_cmd "$ed"; then
    _qpeek_cmd_argv=(vi)
  fi
  if (( $#_qpeek_cmd_env > 0 )); then
    env "${_qpeek_cmd_env[@]}" "${_qpeek_cmd_argv[@]}" "$@" -- "$file"
  else
    "${_qpeek_cmd_argv[@]}" "$@" -- "$file"
  fi
}

_qpeek_handler_jq() {
  emulate -L zsh
  setopt pipe_fail
  local file="$1"; shift
  if [[ ! -t 1 ]]; then
    jq . "$@" -- "$file"
    return $?
  fi
  local -a _qpeek_cmd_env=() _qpeek_cmd_argv=()
  __qpeek_parse_cmd "${PAGER:-less -R}" || _qpeek_cmd_argv=(less -R)
  if [[ "${_qpeek_cmd_argv[1]:t}" == "less" && ${_qpeek_cmd_argv[(Ie)-R]} -eq 0 ]]; then
    _qpeek_cmd_argv+=(-R)
  fi
  jq -C . "$@" -- "$file" | {
    if (( $#_qpeek_cmd_env > 0 )); then env "${_qpeek_cmd_env[@]}" "${_qpeek_cmd_argv[@]}"; else "${_qpeek_cmd_argv[@]}"; fi
  }
}

_qpeek_handler_csv_column() {
  emulate -L zsh
  setopt pipe_fail
  local file="$1"; shift
  local sep=","
  [[ "${file:e:l}" == "tsv" ]] && sep=$'\t'
  if [[ ! -t 1 ]]; then
    column -t -s"$sep" "$@" -- "$file"
    return $?
  fi
  local -a _qpeek_cmd_env=() _qpeek_cmd_argv=()
  __qpeek_parse_cmd "${PAGER:-less -S}" || _qpeek_cmd_argv=(less -S)
  column -t -s"$sep" "$@" -- "$file" | {
    if (( $#_qpeek_cmd_env > 0 )); then env "${_qpeek_cmd_env[@]}" "${_qpeek_cmd_argv[@]}"; else "${_qpeek_cmd_argv[@]}"; fi
  }
}

_qpeek_handler_hexdump() {
  emulate -L zsh
  local file="$1"; shift
  hexdump -C "$@" -- "$file"
}

_qpeek_handler_wezterm() {
  emulate -L zsh
  local file="$1"; shift
  wezterm imgcat "$@" -- "$file"
}

_qpeek_handler_kitty() {
  emulate -L zsh
  local file="$1"; shift
  kitty +kitten icat "$@" -- "$file"
}

_qpeek_handler_pdftotext() {
  emulate -L zsh
  setopt pipe_fail
  local file="$1"; shift
  if [[ ! -t 1 ]]; then
    pdftotext "$@" -- "$file" -
    return $?
  fi
  local -a _qpeek_cmd_env=() _qpeek_cmd_argv=()
  __qpeek_parse_cmd "${PAGER:-less}" || _qpeek_cmd_argv=(less)
  pdftotext "$@" -- "$file" - | {
    if (( $#_qpeek_cmd_env > 0 )); then env "${_qpeek_cmd_env[@]}" "${_qpeek_cmd_argv[@]}"; else "${_qpeek_cmd_argv[@]}"; fi
  }
}

_qpeek_handler_open() {
  emulate -L zsh
  local file="$1"; shift
  local safe_file="$file"
  [[ "$safe_file" == -* ]] && safe_file="./$safe_file"
  if (( $+commands[open] )); then
    open "$@" "$safe_file"
  elif (( $+commands[xdg-open] )); then
    xdg-open "$safe_file" >/dev/null 2>&1 &!
  fi
}

_qpeek_handler_ls() {
  emulate -L zsh
  local file="$1"; shift
  if (( $+commands[eza] )); then
    eza --color=auto --group-directories-first -la "$@" -- "$file"
  elif [[ "$OSTYPE" == darwin* ]]; then
    command ls -laG "$@" -- "$file"
  else
    command ls --color=auto -la "$@" -- "$file"
  fi
}

_qpeek_handler_list_archive() {
  emulate -L zsh
  local file="$1"
  local tar_file="$file"
  [[ "$tar_file" != /* && ( "$tar_file" == -* || "$tar_file" == *:* ) ]] && tar_file="./$tar_file"
  local mime=""
  (( $+commands[file] )) && mime="$(file -L --brief --mime-type -- "$file" 2>/dev/null)"

  case "$mime" in
    application/zip)                    unzip -l -- "$file" ;;
    application/x-7z-compressed)        7z l -- "$file" ;;
    application/x-rar|application/vnd.rar) unrar l -- "$file" ;;
    application/vnd.debian.binary-package) ar t -- "$file" ;;
    application/x-tar|application/gzip|application/x-bzip2|application/x-xz|application/zstd)
      tar -tf "$tar_file" 2>/dev/null || _qlib_cli_err qpeek "cannot list compressed file '$file'"
      ;;
    *)
      case "${file:l}" in
        *.zip)              unzip -l -- "$file" ;;
        *.7z)               7z l -- "$file" ;;
        *.rar)              unrar l -- "$file" ;;
        *.deb)              ar t -- "$file" ;;
        *.tar|*.tar.*|*.tgz|*.tbz2|*.txz) tar -tf "$tar_file" ;;
        *) _qlib_cli_err qpeek "unsupported archive listing format ($mime) for '$file'"; return 1 ;;
      esac
      ;;
  esac
}

# Anti-tarbomb extractor: if an archive contains >1 top-level entry, automatically
# extracts into a fresh subfolder named after the archive stem.
_qpeek_handler_extract() {
  emulate -L zsh
  local file="$1"; shift
  local tar_file="$file"
  [[ "$tar_file" != /* && ( "$tar_file" == -* || "$tar_file" == *:* ) ]] && tar_file="./$tar_file"
  local mime=""
  (( $+commands[file] )) && mime="$(file -L --brief --mime-type -- "$file" 2>/dev/null)"

  local dest="."
  local -a entries=()
  case "${file:l}" in
    *.zip) entries=("${(@f)$(unzip -Z1 -- "$file" 2>/dev/null)}") ;;
    *.tar|*.tar.*|*.tgz|*.tbz2|*.txz) entries=("${(@f)$(tar -tf "$tar_file" 2>/dev/null)}") ;;
  esac

  if (( $#entries > 1 )); then
    local -aU roots=()
    local e r
    for e in "${entries[@]}"; do
      r="${e#./}"
      r="${r%%/*}"
      [[ -n "$r" ]] && roots+=("$r")
      (( $#roots > 1 )) && break
    done
    if (( $#roots > 1 )); then
      local stem="${file:t:r}"
      stem="${stem%.tar}"
      dest="${stem}"
      mkdir -p -- "$dest" || return 1
      _qlib_cli_info qpeek "multiple root entries detected; extracting into './${dest}/'"
    fi
  fi

  case "$mime" in
    application/zip)                       unzip -d "$dest" -- "$file" ;;
    application/x-7z-compressed)           7z x "-o${dest}" -- "$file" ;;
    application/x-rar|application/vnd.rar) unrar x -- "$file" "${dest}/" ;;
    application/x-tar)                     tar -xf "$tar_file" -C "$dest" ;;
    application/gzip)
      if [[ "${file:l}" == (*.tar.gz|*.tgz) ]]; then
        tar -xzf "$tar_file" -C "$dest"
      else
        gunzip -k -- "$file"
      fi
      ;;
    application/x-bzip2)
      if [[ "${file:l}" == (*.tar.bz2|*.tbz2) ]]; then
        tar -xjf "$tar_file" -C "$dest"
      else
        bunzip2 -k -- "$file"
      fi
      ;;
    application/x-xz)
      if [[ "${file:l}" == (*.tar.xz|*.txz) ]]; then
        tar -xJf "$tar_file" -C "$dest"
      else
        unxz -k -- "$file"
      fi
      ;;
    application/zstd)
      if [[ "${file:l}" == *.tar.zst ]]; then
        tar --zstd -xf "$tar_file" -C "$dest"
      else
        unzstd -- "$file"
      fi
      ;;
    application/vnd.debian.binary-package) ar x -- "$file" ;;
    *)
      case "${file:l}" in
        *.tar.bz2|*.tbz2) tar -xjf "$tar_file" -C "$dest" ;;
        *.tar.gz|*.tgz)   tar -xzf "$tar_file" -C "$dest" ;;
        *.tar.xz|*.txz)   tar -xJf "$tar_file" -C "$dest" ;;
        *.tar.zst)        tar --zstd -xf "$tar_file" -C "$dest" ;;
        *.tar)            tar -xf "$tar_file" -C "$dest" ;;
        *.zip)            unzip -d "$dest" -- "$file" ;;
        *.gz)             gunzip -k -- "$file" ;;
        *.bz2)            bunzip2 -k -- "$file" ;;
        *.xz)             unxz -k -- "$file" ;;
        *.zst)            unzstd -- "$file" ;;
        *.7z)             7z x "-o${dest}" -- "$file" ;;
        *.rar)            unrar x -- "$file" "${dest}/" ;;
        *)
          _qlib_cli_err qpeek "unsupported archive format ($mime) for '$file'"
          return 1
          ;;
      esac
      ;;
  esac
}

_qpeek_handler_run_c() {
  emulate -L zsh
  setopt local_traps
  local file="$1"; shift
  local safe_file="$file"; [[ "$safe_file" == -* ]] && safe_file="./$safe_file"
  local comp=""
  for comp in cc clang gcc; do (( $+commands[$comp] )) && break; comp=""; done
  [[ -n "$comp" ]] || { _qlib_cli_err qpeek "no C compiler found"; return 1; }
  local tmp_dir out
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/qpeek_c_XXXXXX")" || return 1
  out="${tmp_dir}/${file:t:r}.out"
  local -i rc=0
  {
    "$comp" "$safe_file" -o "$out" && "$out" "$@"
    rc=$?
  } always {
    rm -rf -- "$tmp_dir" 2>/dev/null
  }
  return $rc
}

_qpeek_handler_run_cpp() {
  emulate -L zsh
  setopt local_traps
  local file="$1"; shift
  local safe_file="$file"; [[ "$safe_file" == -* ]] && safe_file="./$safe_file"
  local comp=""
  for comp in c++ clang++ g++; do (( $+commands[$comp] )) && break; comp=""; done
  [[ -n "$comp" ]] || { _qlib_cli_err qpeek "no C++ compiler found"; return 1; }
  local tmp_dir out
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/qpeek_cpp_XXXXXX")" || return 1
  out="${tmp_dir}/${file:t:r}.out"
  local -i rc=0
  {
    "$comp" "$safe_file" -o "$out" && "$out" "$@"
    rc=$?
  } always {
    rm -rf -- "$tmp_dir" 2>/dev/null
  }
  return $rc
}

_qpeek_handler_run_rust() {
  emulate -L zsh
  setopt local_traps
  local file="$1"; shift
  local safe_file="$file"; [[ "$safe_file" == -* ]] && safe_file="./$safe_file"
  local tmp_dir out
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/qpeek_rs_XXXXXX")" || return 1
  out="${tmp_dir}/${file:t:r}"
  local -i rc=0
  {
    rustc "$safe_file" -o "$out" && "$out" "$@"
    rc=$?
  } always {
    rm -rf -- "$tmp_dir" 2>/dev/null
  }
  return $rc
}

_qpeek_handler_run_go() {
  emulate -L zsh
  local file="$1"; shift
  local safe_file="$file"; [[ "$safe_file" == -* ]] && safe_file="./$safe_file"
  go run "$safe_file" "$@"
}

# ==============================================================================
# Main Dispatcher
# ==============================================================================

qpeek() {
  emulate -L zsh
  zmodload -F zsh/stat b:zstat 2>/dev/null
  zmodload -F zsh/datetime p:EPOCHREALTIME 2>/dev/null
  typeset -g QPEEK_LAST_HANDLER=""

  if (( $# == 0 )); then
    __qpeek_usage 2
    return 1
  fi

  local -i force_pick=0 use_last=0 pop_mode=0 had_dd=0
  local with_handler=""
  local REPLY

  # Parse leading qpeek flags (stop at first positional file or '--' so handler args pass through!)
  while (( $# > 0 )); do
    case "$1" in
      -h|--help)
        __qpeek_usage 1
        return 0
        ;;
      -p|--pick)
        force_pick=1; shift
        ;;
      -P|--pop)
        pop_mode=1; shift
        ;;
      -w|--with)
        if (( $# < 2 )); then
          _qlib_cli_err qpeek "$1 requires a handler name"
          return 1
        fi
        with_handler="$2"; shift 2
        ;;
      --with=*)
        with_handler="${1#--with=}"; shift
        ;;
      -w*)
        with_handler="${1#-w}"; shift
        ;;
      -|--last)
        use_last=1; force_pick=1; shift
        ;;
      --stats|--list)
        shift
        __qpeek_show_stats "${1:-}"
        return $?
        ;;
      --pin)
        if (( $# < 3 )); then
          _qlib_cli_err qpeek "usage: qpeek --pin <ext> <handler>"
          return 1
        fi
        if [[ -z "${QPEEK_HANDLER_TIERS[$3]:-}" ]]; then
          _qlib_cli_err qpeek "unknown handler '${3}'"
          _qlib_cli_hint "known handlers: ${(j:, :)${(@ko)QPEEK_HANDLER_TIERS}}"
          return 1
        fi
        __qpeek_norm_ctx "$2"
        local pctx="$REPLY"
        __qpeek_habit_mutate pin "$pctx" "$3"
        if __qpeek_is_auto_eligible "$3"; then
          _qlib_cli_ok "pinned '${3}' for ${pctx} (auto-open)"
        else
          _qlib_cli_ok "pinned '${3}' for ${pctx} (first in picker; non-pure handlers still ask)"
        fi
        return 0
        ;;
      --unpin)
        if (( $# < 2 )); then
          _qlib_cli_err qpeek "usage: qpeek --unpin <ext>"
          return 1
        fi
        __qpeek_norm_ctx "$2"
        __qpeek_habit_mutate unpin "$REPLY"
        _qlib_cli_ok "unpinned ${REPLY}"
        return 0
        ;;
      --ask)
        if (( $# < 2 )); then
          _qlib_cli_err qpeek "usage: qpeek --ask <ext>"
          return 1
        fi
        __qpeek_norm_ctx "$2"
        local actx="$REPLY"
        __qpeek_habit_mutate ask "$actx"
        _qlib_cli_ok "always-ask ${REPLY} for ${actx}"
        return 0
        ;;
      --forget)
        if (( $# < 2 )); then
          _qlib_cli_err qpeek "usage: qpeek --forget <ext|--all>"
          return 1
        fi
        if [[ "$2" == "--all" || "$2" == "all" ]]; then
          __qpeek_habit_mutate forget "--all"
          _qlib_cli_ok "cleared all qpeek habits"
        else
          __qpeek_norm_ctx "$2"
          __qpeek_habit_mutate forget "$REPLY"
          _qlib_cli_ok "forgot habits for ${REPLY}"
        fi
        return 0
        ;;
      --clear-cache)
        __qpeek_habit_mutate forget "--all"
        # Also remove legacy cache file if present
        local legacy="${XDG_CACHE_HOME:-$HOME/.cache}/qpeek/history"
        [[ -f "$legacy" ]] && _qlib_cache_remove "$legacy"
        _qlib_cli_ok "cleared all qpeek habits & cache"
        return 0
        ;;
      --)
        had_dd=1; shift; break
        ;;
      -*)
        _qlib_cli_err qpeek "unknown option '$1'"
        __qpeek_usage 2
        return 1
        ;;
      *)
        break
        ;;
    esac
  done

  local file=""
  local -a args=() raw_args=()

  if (( use_last )); then
    __qpeek_last_file
    if [[ ! -r "$REPLY" ]]; then
      _qlib_cli_err qpeek "no previous file recorded"
      return 1
    fi
    # Read NUL-delimited path (with fallback for legacy newline-delimited last.tsv)
    if ! IFS= read -r -d '' file < "$REPLY"; then
      IFS= read -r file < "$REPLY"
    fi
    file="${file%$'\n'}"
    raw_args=("$@")
  else
    if (( $# == 0 )); then
      __qpeek_usage 2
      return 1
    fi
    file="$1"
    shift
    raw_args=("$@")
  fi

  # Also allow trailing qpeek flags after the file path (e.g. `qpeek ./foo -p`,
  # `qpeek ./foo -w editor`, `qpeek ./foo --pop`), stopping at `--`
  local -i seen_dd=$had_dd ri=1 rlen=${#raw_args}
  local rarg=""
  while (( ri <= rlen )); do
    rarg="${raw_args[ri]}"
    if (( ! seen_dd )); then
      case "$rarg" in
        --)
          seen_dd=1; (( ri++ )); continue
          ;;
        -p|--pick)
          force_pick=1; (( ri++ )); continue
          ;;
        -P|--pop)
          pop_mode=1; (( ri++ )); continue
          ;;
        -w|--with)
          if (( ri >= rlen )); then
            _qlib_cli_err qpeek "$rarg requires a handler name"
            return 1
          fi
          with_handler="${raw_args[ri + 1]}"
          (( ri += 2 )); continue
          ;;
        --with=*)
          with_handler="${rarg#--with=}"; (( ri++ )); continue
          ;;
      esac
    fi
    args+=("$rarg")
    (( ri++ ))
  done

  # --pop only spawns a floating pane inside tmux; outside tmux use normal inline behavior
  if (( pop_mode )) && [[ -z "${TMUX:-}" || $+commands[tmux] -eq 0 ]]; then
    pop_mode=0
  fi

  if [[ -L "$file" && ! -e "$file" ]]; then
    _qlib_cli_err qpeek "broken symlink: '$file'"
    return 1
  elif [[ ! -e "$file" ]]; then
    _qlib_cli_err qpeek "path not found: '$file'"
    return 1
  elif [[ ! -r "$file" ]]; then
    _qlib_cli_err qpeek "permission denied: '$file'"
    return 1
  elif [[ -d "$file" && ! -x "$file" ]]; then
    _qlib_cli_err qpeek "cannot enter directory: '$file'"
    return 1
  fi

  # Classify target & expand candidate handlers
  local qpeek_ctx="" qpeek_category="" qpeek_ext_display=""
  __qpeek_classify "$file"

  local -a reply=() _qpeek_seen_lbls=()
  __qpeek_expand "$qpeek_category"
  local -a raw_options=("${reply[@]}")

  local -a available=() unavailable=()
  local opt
  for opt in "${raw_options[@]}"; do
    if __qpeek_cmd_available "$opt"; then
      available+=("$opt")
    else
      unavailable+=("$opt")
    fi
  done

  if (( ! $#available )) && [[ -z "$with_handler" ]]; then
    local -a names=()
    for opt in "${raw_options[@]}"; do
      names+=("${opt%%:*}")
    done
    _qlib_cli_err qpeek "no available handlers for '${file:t}' (${qpeek_category})"
    _qlib_cli_hint "install one of: ${(j:, :)names}"
    return 1
  fi

  # Evaluate habit learning & rank available handlers
  local -a qpeek_ranked_avail=()
  local qpeek_decision="" qpeek_pinned_lbl=""
  local -i qpeek_always_ask=0 qpeek_top_streak=0
  (( $#available > 0 )) && __qpeek_evaluate_habits "$qpeek_ctx" "${available[@]}"

  local -a all_opts=("${qpeek_ranked_avail[@]}" "${unavailable[@]}")
  local -i avail_count=${#qpeek_ranked_avail}

  # Save last peeked file NUL-delimited for `q -` / `q --last`
  __qpeek_last_file
  _qlib_cache_write_atomic "$REPLY" "${file:a}"$'\0'

  # Format compact file size for header metadata
  local meta_size=""
  if [[ -f "$file" ]] && (( $+builtins[zstat] )); then
    local -a st
    if zstat -A st +size -- "$file" 2>/dev/null; then
      _qlib_cli_fmt_bytes "${st[1]}"
      meta_size="$REPLY"
    fi
  fi

  # Explicit --with=<handler> bypasses picker (also allows cross-category overrides like `-w editor`)
  if [[ -n "$with_handler" ]]; then
    local matched=""
    for opt in "${qpeek_ranked_avail[@]}"; do
      if [[ "${opt%%:*}" == "$with_handler" ]]; then
        matched="$opt"
        break
      fi
    done
    if [[ -z "$matched" ]] && __qpeek_resolve_any_handler "$with_handler" && __qpeek_cmd_available "$REPLY"; then
      matched="$REPLY"
    fi
    if [[ -z "$matched" ]]; then
      _qlib_cli_err qpeek "handler '$with_handler' is not available for '${file:t}'"
      local -a avail_names=()
      for opt in "${qpeek_ranked_avail[@]}"; do avail_names+=("${opt%%:*}"); done
      _qlib_cli_hint "available: ${(j:, :)avail_names}"
      return 1
    fi
    __qpeek_habit_record "$qpeek_ctx" "$with_handler"
    if (( pop_mode && $#args == 0 )); then
      __qpeek_exec_pop "$matched" "$file"
    else
      __qpeek_exec_handler "$matched" "$file" "${args[@]}"
    fi
    return $?
  fi

  # Non-TTY pipeline fallback: pick top pure handler silently without TUI
  if [[ ! -t 0 || ! -t 1 ]]; then
    local chosen="${qpeek_ranked_avail[1]}"
    local chosen_lbl="${chosen%%:*}"
    if ! __qpeek_is_auto_eligible "$chosen_lbl"; then
      _qlib_cli_err qpeek "refusing to auto-run non-pure handler '${chosen_lbl}' without an interactive TTY"
      _qlib_cli_hint "pass --with=<handler> explicitly"
      return 1
    fi
    __qpeek_exec_handler "$chosen" "$file" "${args[@]}"
    return $?
  fi

  local selected_opt="" selected_lbl="" overridden_lbl=""
  local -i was_auto=0 rc=0
  local -F t0=0.0 t1=0.0

  # Tier-1 Immediate Pure Auto-Pick -> execute immediately, then show post-open bar ONLY for fast inline viewers!
  if (( ! force_pick )) && [[ "$qpeek_decision" == "auto" ]]; then
    selected_opt="${qpeek_ranked_avail[1]}"
    selected_lbl="${selected_opt%%:*}"
    was_auto=1
    __qpeek_habit_record "$qpeek_ctx" "$selected_lbl"
    if (( pop_mode && $#args == 0 )); then
      __qpeek_exec_pop "$selected_opt" "$file"
      return $?
    fi
    t0=$EPOCHREALTIME
    __qpeek_exec_handler "$selected_opt" "$file" "${args[@]}"
    rc=$?
    t1=$EPOCHREALTIME

    # Never trap the user in a post-open countdown after fullscreen TUIs, editors, or interactive pagers!
    while (( rc != 130 )) && __qpeek_should_show_post_bar "$selected_lbl" "$(( t1 - t0 ))"; do
      local qpeek_post_action="done"
      __qpeek_post_bar "$file" "$qpeek_ctx" "$qpeek_ext_display" "$selected_lbl" "$qpeek_pinned_lbl" "$qpeek_always_ask" "${qpeek_ranked_avail[@]}"

      case "$qpeek_post_action" in
        done)
          return $rc
          ;;
        rerun)
          t0=$EPOCHREALTIME
          __qpeek_exec_handler "$selected_opt" "$file" "${args[@]}"
          rc=$?
          t1=$EPOCHREALTIME
          ;;
        switch:*)
          local -i sw_idx=${qpeek_post_action#switch:}
          local new_opt="${qpeek_ranked_avail[sw_idx]:-}"
          [[ -n "$new_opt" ]] || return $rc
          local new_lbl="${new_opt%%:*}"
          if [[ "$new_lbl" != "$selected_lbl" ]]; then
            __qpeek_habit_record "$qpeek_ctx" "$new_lbl" "$selected_lbl"
          fi
          selected_opt="$new_opt"
          selected_lbl="$new_lbl"
          t0=$EPOCHREALTIME
          __qpeek_exec_handler "$selected_opt" "$file" "${args[@]}"
          rc=$?
          t1=$EPOCHREALTIME
          ;;
        pick)
          overridden_lbl="$selected_lbl"
          was_auto=0
          break
          ;;
      esac
    done
    (( was_auto )) && return $rc
  fi

  # Interactive Picker (Tier 2 countdown, Tier 3 pick, -p/--pick, or switched from post-bar)
  local -i do_countdown=0
  if (( ! force_pick )) && [[ -z "$overridden_lbl" && "$qpeek_decision" == "countdown" ]]; then
    do_countdown=1
  fi

  local qpeek_picked_opt="" qpeek_picker_action="abort"
  __qpeek_picker_ui "$file" "$qpeek_ctx" "$qpeek_ext_display" "$meta_size" \
    $do_countdown $avail_count "$qpeek_pinned_lbl" $qpeek_always_ask "${all_opts[@]}"
  local -i ui_rc=$?

  if (( ui_rc == 130 )); then
    return 130
  elif [[ "$qpeek_picker_action" != "run" || -z "$qpeek_picked_opt" ]]; then
    return 0
  fi

  selected_opt="$qpeek_picked_opt"
  selected_lbl="${selected_opt%%:*}"
  __qpeek_habit_record "$qpeek_ctx" "$selected_lbl" "$overridden_lbl"
  if (( pop_mode && $#args == 0 )); then
    __qpeek_exec_pop "$selected_opt" "$file"
  else
    __qpeek_exec_handler "$selected_opt" "$file" "${args[@]}"
  fi
}

alias q=qpeek

# ==============================================================================
# qpeek — Zsh Completions
# ==============================================================================

_qpeek_known_exts() {
  local -a exts=("${(@ko)_QPEEK_FLAT_MAP}")
  _describe -t extensions 'extension' exts
}

_qpeek_saved_ctxs() {
  local REPLY
  __qpeek_habits_file
  local -aU ctxs=()
  if [[ -r "$REPLY" ]]; then
    local ctx rest disp
    while IFS=$'\t' read -r ctx rest; do
      [[ -z "$ctx" || "$ctx" == \#* ]] && continue
      if [[ "$ctx" == ext:* ]]; then
        disp="${ctx#ext:}"
      else
        disp="${ctx//:/\\:}"
      fi
      ctxs+=("$disp")
    done < "$REPLY"
  fi
  ctxs+=("--all:Forget all learned habits")
  _describe -V -t contexts 'learned context' ctxs
}

_qpeek_all_handlers() {
  local -a handlers=("${(@ko)QPEEK_HANDLER_TIERS}")
  _describe -t handlers 'qpeek handler' handlers
}

_qpeek() {
  local context state state_descr line
  typeset -A opt_args

  _arguments -S -C \
    '(- *)'{-h,--help}'[Show usage]' \
    '(-p --pick)'{-p,--pick}'[Always open interactive picker]' \
    '(-P --pop)'{-P,--pop}'[Open preview in a centered tmux floating pane]' \
    '(-w --with)'{-w+,--with=}'[Run a specific handler directly]:handler:_qpeek_all_handlers' \
    '(-p --pick -h --help --stats --list --pin --unpin --ask --forget --clear-cache)'{-,--last}'[Re-open picker for the most recently peeked file]' \
    '(- *)--stats[Show learned habit scores and auto-pick status]:extension:_qpeek_known_exts' \
    '(- *)--list[Alias for --stats]:extension:_qpeek_known_exts' \
    '(- *)--pin[Pin a handler for an extension]:extension:_qpeek_known_exts:handler:_qpeek_all_handlers' \
    '(- *)--unpin[Clear pin for an extension]:extension:_qpeek_known_exts' \
    '(- *)--ask[Toggle always-ask mode for an extension]:extension:_qpeek_known_exts' \
    '(- *)--forget[Forget learned habit for an extension]:context:_qpeek_saved_ctxs' \
    '(- *)--clear-cache[Clear all learned habits]' \
    '1:file or directory:_files' \
    '*:handler arguments:_default'
}
if (( $+functions[compdef] )); then compdef _qpeek qpeek q; fi
