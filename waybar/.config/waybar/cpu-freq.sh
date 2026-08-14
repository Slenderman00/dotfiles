#!/bin/bash
max_freq=$(cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq 2>/dev/null | sort -n | tail -1)
ghz=$(awk "BEGIN {printf \"%.1f\", $max_freq / 1000000}")
echo "${ghz}G "
