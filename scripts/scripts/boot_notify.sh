#!/bin/bash
hostname=$(hostname)
uptime_str=$(uptime -s)

(
echo "System $hostname booted at $uptime_str"
echo
echo "Previous shutdowns:"
last -x shutdown | head -3
) | system-mail "Boot Alert: $hostname"
