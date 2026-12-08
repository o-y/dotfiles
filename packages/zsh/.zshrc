if [[ -n "$ZSH_PROFILE" ]]; then
  zmodload zsh/zprof
  source ~/dotfiles/custom/init.zsh
  zprof
else
  source ~/dotfiles/custom/init.zsh
fi
# Added by Antigravity IDE
export PATH="/Users/slyo/.antigravity-ide/antigravity-ide/bin:$PATH"
