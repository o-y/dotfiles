_eval_binary \
    "$commands[zsh-patina]" \
    "/usr/local/bin/zsh-patina" \
    "$HOME/.cargo/bin/zsh-patina" \
    -- activate || return 1

[[ -S "${TMPDIR%/}/zsh-patina/daemon.sock" ]] || (zsh-patina start &>/dev/null &!)
