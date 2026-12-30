# ==============================================================================
# Prompt Appearance
# ==============================================================================

setopt PROMPT_SUBST

COLOUR_USR=$'%{\e[38;5;255m%}'
COLOUR_AT=$'%{\e[38;5;250m%}'
COLOUR_DIR=$'%{\e[38;5;38m%}'
COLOUR_GIT=$'%{\e[38;5;219m%}'
COLOUR_PY=$'%{\e[38;5;250m%}'
COLOUR_DIR_ENV=$'%{\e[38;5;250m%}'
COLOUR_DEF=$'%{\e[38;5;250m%}'
NEWLINE=$'\n'

typeset -g __PROMPT_GIT=""
typeset -g __PROMPT_PY=""
typeset -g __PROMPT_DIRENV=""

# Variables inside PROMPT are expanded per-prompt via PROMPT_SUBST
PROMPT="%B${COLOUR_USR}%n${COLOUR_AT}@${COLOUR_USR}%m ${COLOUR_DIR}%~${COLOUR_GIT}\${__PROMPT_GIT}${COLOUR_PY}\${__PROMPT_PY}${COLOUR_DIR_ENV}\${__PROMPT_DIRENV}${COLOUR_DEF}${NEWLINE}~%b "


# ==============================================================================
# Segment Providers
# ==============================================================================

# Reads the current git branch directly from .git/HEAD into $REPLY.
_prompt_git_branch() {
  local dir="${PWD:P}" gitdir="" head=""

  while true; do
    if [[ -d "$dir/.git" ]]; then
      gitdir="$dir/.git"
      break
    elif [[ -f "$dir/.git" && -r "$dir/.git" ]]; then
      IFS= read -r gitdir 2>/dev/null < "$dir/.git" || [[ -n "$gitdir" ]] || return 1
      gitdir="${gitdir%$'\r'}"
      if [[ "$gitdir" == "gitdir: "* ]]; then
        gitdir="${gitdir#gitdir: }"
        [[ "$gitdir" != /* ]] && gitdir="$dir/$gitdir"
        break
      fi
      return 1
    fi
    [[ "$dir" == "/" || -z "$dir" ]] && return 1
    dir="${dir:h}"
  done

  [[ -r "$gitdir/HEAD" ]] || return 1
  IFS= read -r head 2>/dev/null < "$gitdir/HEAD" || [[ -n "$head" ]] || return 1
  head="${head%$'\r'}"

  if [[ "$head" == "ref: refs/heads/"* ]]; then
    REPLY="${head#ref: refs/heads/}"
  elif [[ "$head" == "ref: "* ]]; then
    REPLY="${head#ref: }"
  elif [[ -n "$head" ]]; then
    REPLY="HEAD"
  else
    return 1
  fi
}

_update_prompt_info() {
  # Git branch (escape '%' so branch names cannot inject prompt sequences)
  local REPLY=""
  if _prompt_git_branch; then
    __PROMPT_GIT=" [${REPLY//\%/%%}]"
  else
    __PROMPT_GIT=""
  fi

  # Python virtual environment
  local env_name=""
  if [[ -n "${VIRTUAL_ENV-}" ]]; then
    env_name="${VIRTUAL_ENV:t}"
  elif [[ -n "${CONDA_DEFAULT_ENV-}" && -n "${PIXI_PROJECT_NAME-}" ]]; then
    env_name="cp:$CONDA_DEFAULT_ENV"
  elif [[ -n "${CONDA_DEFAULT_ENV-}" ]]; then
    env_name="c:$CONDA_DEFAULT_ENV"
  fi
  [[ -n "$env_name" ]] && __PROMPT_PY=" [py:${env_name//\%/%%}]" || __PROMPT_PY=""

  # Direnv
  [[ -n "${DIRENV_DIFF-}" ]] && __PROMPT_DIRENV=" [d]" || __PROMPT_DIRENV=""
}


# ==============================================================================
# Hook
# ==============================================================================

typeset -gaU precmd_functions
precmd_functions+=(_update_prompt_info)
