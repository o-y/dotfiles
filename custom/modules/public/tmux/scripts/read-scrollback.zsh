#!/usr/bin/env zsh
# Opens the current tmux pane's scrollback buffer in $EDITOR inside a new window.

pane_id="${1-}"
typeset -a target_flag=()
[[ -n "$pane_id" ]] && target_flag=(-t "$pane_id")

tmp_file="$(mktemp "${TMPDIR:-/tmp}/tmux-buffer.XXXXXX")" || exit 1

if ! tmux capture-pane "${target_flag[@]}" -p -S -300000 >| "$tmp_file"; then
  rm -f "$tmp_file"
  exit 1
fi

ed=(${(@Q)${(z)${EDITOR:-nvim}}})
tmux new-window "${target_flag[@]}" "${(j: :)${(@q)ed}} ${(q)tmp_file}; rm -f ${(q)tmp_file}" || rm -f "$tmp_file"
