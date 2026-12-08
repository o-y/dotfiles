if [[ -n "$ZSH_PROFILE" ]]; then
  zmodload zsh/zprof
  source ~/dotfiles/custom/init.zsh
  zprof
else
  source ~/dotfiles/custom/init.zsh
fi

# bun completions
[ -s "/Users/zv/.bun/_bun" ] && source "/Users/zv/.bun/_bun"
