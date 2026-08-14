#
# ~/.bashrc
#

# If not running interactively, don't do anything
[[ $- != *i* ]] && return

alias ls='ls --color=auto'
alias grep='grep --color=auto'
PS1='[\u@\h \W]\$ '

# Created by `pipx` on 2024-05-29 07:43:06
export PATH="$PATH:/home/joar/.local/bin"

export ANDROID_SDK_ROOT=~/Android/sdk
export ANDROID_HOME=~/Android/sdk
export ANDROID_AVD_HOME=~/.android/avd

#export JAVA_HOME=/usr/lib/jvm/java-11-openjdk
#export PATH=$JAVA_HOME/bin:$PATH

export CFLAGS="-I/usr/include/python3.13"
[ -s "/home/joar/.jabba/jabba.sh" ] && source "/home/joar/.jabba/jabba.sh"

# alias code='codium'
alias zed='zeditor'

export PATH="$HOME/.pyenv/bin:$PATH"
eval "$(pyenv init --path)"
eval "$(pyenv init -)"
export LD_LIBRARY_PATH=/usr/lib:/opt/cuda/lib64:$LD_LIBRARY_PATH
