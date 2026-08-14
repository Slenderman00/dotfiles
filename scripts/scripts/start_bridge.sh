#!/bin/bash
# /home/joar/start-bridge.sh

# Initial delay
sleep 60

# Set environment
export PATH=/usr/bin:/bin:/usr/local/bin 
export HOME=/home/joar

# Wait for DNS to be working
echo "Waiting for network..." >> $HOME/protonmail-bridge.log
for i in {1..30}; do
  if ping -c1 proton.me &>/dev/null; then
    echo "Network is up, starting bridge" >> $HOME/protonmail-bridge.log
    break
  fi
  echo "Attempt $i: Network not ready yet" >> $HOME/protonmail-bridge.log
  sleep 10
done

# Start bridge
/usr/bin/protonmail-bridge --noninteractive >> $HOME/protonmail-bridge.log 2>&1
