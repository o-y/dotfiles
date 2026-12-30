# ==============================================================================
# Configuration
# ==============================================================================

STATIC_LOADER="$HOME/.zsh_static_loader.zsh"
STATIC_LOADER_DEFER="$HOME/.zsh_static_loader_defer.zsh"
EAGERLY_INIT_DOTFILES="$HOME/.eagerly_init_zsh_static_loader"
_DOTFILES_INIT_SCRIPT="$0"


# ==============================================================================
# Cache Management
# ==============================================================================

# Populates $reply with watched source files newer than $STATIC_LOADER.
_zsh_find_stale_sources() {
  setopt local_options extended_glob

  local script_path="${_DOTFILES_INIT_SCRIPT:A}"
  local custom_dir="${script_path:h}"
  local modules_dir="${custom_dir}/modules"

  local -a watched=(
    "${custom_dir}/hooks.zsh"
    "${custom_dir}/compiler.zsh"
    "$script_path"
    "$modules_dir"
    "$modules_dir"/(dependencies|public|private|goog)/**/*.zsh~*/(.pixi|.build|.git|.pytest_cache|node_modules)/*(N)
  )

  reply=( ${^watched}(Nne:'[[ $REPLY -nt $STATIC_LOADER ]]':) )
}

# Rebuilds the static loader; forwards optional flags (e.g. --quarantine).
_rebuild_loader() {
  local script_path="${_DOTFILES_INIT_SCRIPT:A}"

  PATH_TO_SCRIPT="$script_path"
  MODULES_DIR="${script_path:h}/modules"

  source "${script_path:h}/hooks.zsh"
  source "${script_path:h}/compiler.zsh"
  generate_static_loader "$@"
}

_notify_zle() {
  local msg="$1"
  if (( $+functions[zsh-defer] )); then
    zsh-defer -12pr -c "zle && zle -M ${(q)msg}"
  else
    zle && zle -M "$msg"
  fi
}

TRAPUSR1() {
  typeset -g _ZSH_LOADER_SESSION_FAILED=0
  _notify_zle "[dotfiles] zsh cache regenerated — run 'dotfiles reload' to apply"
}

TRAPUSR2() {
  typeset -g _ZSH_LOADER_SESSION_FAILED=1
  _notify_zle "[dotfiles] zsh cache rebuild FAILED (previous cache kept) — run 'dotfiles errors' to inspect"
}

_check_and_rebuild() {
  local is_sync=$1
  local -a reply=()

  _zsh_find_stale_sources
  (( ${#reply} == 0 )) && return 0

  if (( is_sync )); then
    echo "zsh-load cache is out-of-date. Regenerating synchronously..."
    if _rebuild_loader; then
      exec zsh
    else
      print -u2 -r -- "[dotfiles] Rebuild failed; continuing with previous cache."
      return 1
    fi
  else
    local log_file="$HOME/.zsh_loader_regen.log"
    zmodload -F zsh/datetime b:strftime p:EPOCHSECONDS 2>/dev/null
    local ts=""
    if (( $+builtins[strftime] )); then
      strftime -s ts '%Y-%m-%dT%H:%M:%S' "$EPOCHSECONDS"
    else
      ts="$(date '+%Y-%m-%dT%H:%M:%S')"
    fi

    if _rebuild_loader 2>/dev/null; then
      print -r -- "[$ts] zsh-load cache regenerated (sources changed) — run 'dotfiles reload' to apply" \
        >> "$log_file"
      kill -USR1 $$
    else
      print -r -- "[$ts] zsh-load cache rebuild FAILED (previous cache preserved) — run 'dotfiles errors' to inspect" \
        >> "$log_file"
      kill -USR2 $$
    fi
  fi
}

# Idle hook registered by hooks.zsh to check loader freshness in the background.
_zsh_check_stale_loader() {
  [[ -f "$EAGERLY_INIT_DOTFILES" ]] && return 0
  _check_and_rebuild false &!
}


# ==============================================================================
# Startup
# ==============================================================================

if [[ -f "$STATIC_LOADER" && -f "$STATIC_LOADER_DEFER" && ! -f "$EAGERLY_INIT_DOTFILES" ]]; then
  source "$STATIC_LOADER"
elif [[ ! -f "$STATIC_LOADER" || ! -f "$STATIC_LOADER_DEFER" ]]; then
  echo "Generating zsh-load cache..."
  if _rebuild_loader || _rebuild_loader --quarantine; then
    exec zsh
  else
    print -u2 -r -- "[dotfiles] Critical: failed to generate initial zsh cache."
  fi
else
  _check_and_rebuild true
  source "$STATIC_LOADER"
fi
