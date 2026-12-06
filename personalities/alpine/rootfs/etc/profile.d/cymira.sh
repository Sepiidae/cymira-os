case ":$PATH:" in *:/run/cymira/bin:*) ;; *) PATH="$PATH:/run/cymira/bin" ;; esac
export PATH
export HOME=/home/root
[ -d "$HOME" ] && cd "$HOME"
PS1='\u@\h:\w\$ '
