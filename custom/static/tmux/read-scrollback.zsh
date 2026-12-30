pane_id="${1-}"
tmp_file="$(mktemp "${TMPDIR:-/tmp}/tmux-buffer.XXXXXX")" || exit 1

if ! tmux capture-pane ${pane_id:+-t "$pane_id"} -p -S -300000 >| "$tmp_file"; then
  rm -f "$tmp_file"
  exit 1
fi

ed=(${(@Q)${(z)${EDITOR:-nvim}}})
tmux new-window ${pane_id:+-t "$pane_id"} "${(j: :)${(@q)ed}} ${(q)tmp_file}; rm -f ${(q)tmp_file}" || rm -f "$tmp_file"
