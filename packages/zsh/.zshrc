if [[ -n "${ZSH_PROFILE-}" ]]; then
  zmodload zsh/zprof
  source ~/dotfiles/custom/init.zsh
  zprof
else
  source ~/dotfiles/custom/init.zsh
fi
