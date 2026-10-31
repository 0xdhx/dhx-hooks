if [ -n "$1" ]; then V="; git push '-\$F' origin main"; else V="; git push -\$F origin main"; fi
bash -c "echo $V"
