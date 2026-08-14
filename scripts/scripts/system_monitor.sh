#!/bin/bash
#
# system_monitor.sh - System monitoring script for Arch Linux desktop with email notifications
# Run this script every minute using crontab:
# * * * * * /path/to/system_monitor.sh
#
# To clear alert suppressions:
# /path/to/system_monitor.sh --clear-cooldowns
#

# Configuration variables - customize these values
CPU_THRESHOLD=90          # CPU usage percentage threshold
MEM_THRESHOLD=90          # Memory usage percentage threshold
DISK_THRESHOLD=90         # Disk usage percentage threshold
LOAD_THRESHOLD=$(nproc)   # Load average threshold (number of cores)
MAX_CONNECTIONS=1000      # Maximum allowed network connections
MONITOR_LOG="/var/log/system_monitor.log"  # Log file for this script
COOLDOWN_MINUTES=10       # Minutes to wait before sending another alert of the same type

# Create log directory if it doesn't exist
mkdir -p "$(dirname "$MONITOR_LOG")"

# Log function
log_message() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" >> "$MONITOR_LOG"
}

# Function to clear all alert suppression files
clear_cooldowns() {
    rm -f /tmp/system_monitor_*.last
    log_message "All alert cooldowns cleared"
    echo "All alert suppressions cleared. Alerts can now be sent immediately."
}

# Check if script was called with --clear-cooldowns parameter
if [ "$1" = "--clear-cooldowns" ]; then
    clear_cooldowns
    exit 0
fi

# Initialize script
log_message "Starting system monitoring scan"

# Helper function to check cooldown period
check_cooldown() {
    local alert_type="$1"
    local cooldown_file="/tmp/system_monitor_${alert_type}.last"
    
    # If cooldown file doesn't exist, we're good to send an alert
    if [ ! -f "$cooldown_file" ]; then
        touch "$cooldown_file"
        return 0
    fi
    
    # Check if we're still in cooldown period
    local last_alert=$(stat -c %Y "$cooldown_file")
    local current_time=$(date +%s)
    local time_diff=$((current_time - last_alert))
    local cooldown_seconds=$((COOLDOWN_MINUTES * 60))
    
    if [ "$time_diff" -ge "$cooldown_seconds" ]; then
        touch "$cooldown_file"
        return 0
    else
        return 1
    fi
}

# Function to send mail notification
send_alert() {
    local alert_type="$1"
    local subject="$2"
    local message="$3"
    local hostname=$(hostname)
    
    # Add hostname to subject
    local subject_with_hostname="[${hostname}] ${subject}"
    
    if check_cooldown "$alert_type"; then
        echo "$message" | system-mail "$subject_with_hostname"
        log_message "Alert sent: $subject_with_hostname"
        return 0
    else
        log_message "Alert suppressed (cooldown): $subject_with_hostname"
        return 1
    fi
}

# Check CPU usage
check_cpu() {
    local cpu_usage=$(top -bn1 | grep "Cpu(s)" | awk '{print $2 + $4}')
    cpu_usage=${cpu_usage%.*}  # Remove decimal part
    
    if [ "$cpu_usage" -ge "$CPU_THRESHOLD" ]; then
        local top_processes=$(ps aux --sort=-%cpu | head -6)
        local message="High CPU usage detected: ${cpu_usage}%\n\nTop CPU consuming processes:\n${top_processes}\n\nSystem load: $(uptime)"
        send_alert "cpu" "ALERT: High CPU Usage - ${cpu_usage}%" "$message"
    fi
}

# Check memory usage
check_memory() {
    local mem_info=$(free -m)
    local total_mem=$(echo "$mem_info" | grep "Mem:" | awk '{print $2}')
    local used_mem=$(echo "$mem_info" | grep "Mem:" | awk '{print $3}')
    local mem_usage=$((used_mem * 100 / total_mem))
    
    if [ "$mem_usage" -ge "$MEM_THRESHOLD" ]; then
        local top_processes=$(ps aux --sort=-%mem | head -6)
        local message="High memory usage detected: ${mem_usage}% (${used_mem}MB/${total_mem}MB)\n\nTop memory consuming processes:\n${top_processes}"
        send_alert "memory" "ALERT: High Memory Usage - ${mem_usage}%" "$message"
    fi
}

# Check disk usage
check_disk() {
    local disk_info=$(df -h | grep -vE "^Filesystem|tmpfs|cdrom|loop")
    local has_alert=false
    local alert_message="Disk space critical on the following mount points:\n\n"
    
    while read -r line; do
        local usage=$(echo "$line" | awk '{print $5}' | sed 's/%//')
        local mount=$(echo "$line" | awk '{print $6}')
        local size=$(echo "$line" | awk '{print $2}')
        local used=$(echo "$line" | awk '{print $3}')
        local avail=$(echo "$line" | awk '{print $4}')
        
        if [ "$usage" -ge "$DISK_THRESHOLD" ]; then
            has_alert=true
            alert_message+="Mount: $mount\nUsage: $usage% ($used/$size)\nAvailable: $avail\n\n"
        fi
    done <<< "$disk_info"
    
    if [ "$has_alert" = true ]; then
        send_alert "disk" "ALERT: Disk Space Critical" "$alert_message"
    fi
}

# Check system load
check_load() {
    local load=$(uptime | awk -F'[a-z]:' '{ print $2}' | awk -F', ' '{ print $1 }' | tr -d ' ')
    local load_int=${load%.*}  # Get integer part of load
    
    if [ "$load_int" -gt "$LOAD_THRESHOLD" ]; then
        local message="System load is high: $load (threshold: $LOAD_THRESHOLD)\nThis may indicate the system is overloaded.\n\nCurrent running processes: $(ps aux | wc -l)\nUptime: $(uptime)"
        send_alert "load" "ALERT: High System Load - $load" "$message"
    fi
}

# Critical services check removed as requested

# Check for network connections
check_network() {
    local current_connections=$(netstat -an | grep -c 'ESTABLISHED')
    
    if [ "$current_connections" -gt "$MAX_CONNECTIONS" ]; then
        local conn_details=$(netstat -an | grep 'ESTABLISHED' | awk '{print $5}' | cut -d: -f1 | sort | uniq -c | sort -rn | head -10)
        local message="Excessive network connections: $current_connections (max: $MAX_CONNECTIONS)\n\nTop connection sources:\n$conn_details"
        send_alert "network" "ALERT: High Network Connection Count" "$message"
    fi
}

# Check for failed SSH logins
check_ssh_failures() {
    local ssh_failures=$(grep "Failed password" /var/log/auth.log | grep -c "$(date +"%b %d")")
    
    if [ "$ssh_failures" -gt 5 ]; then
        local failure_details=$(grep "Failed password" /var/log/auth.log | grep "$(date +"%b %d")" | tail -10)
        local message="Multiple SSH login failures detected today: $ssh_failures\n\nRecent failures:\n$failure_details"
        send_alert "ssh" "ALERT: Multiple SSH Login Failures" "$message"
    fi
}

# Package update monitoring has been removed as requested

# Check for restart required (Arch Linux)
check_restart_required() {
    # Check running kernel version
    local running_kernel=$(uname -r)
    
    # Check installed kernel version
    local installed_kernel=$(pacman -Q linux | awk '{print $2}')
    
    # Extract the base version without Arch-specific suffixes
    # For running kernel, remove everything after the first dash (if present)
    local running_version=$(echo "$running_kernel" | sed 's/-.*//')
    
    # For installed kernel, remove everything after the last dash plus the .arch1, etc.
    local installed_version=$(echo "$installed_kernel" | sed 's/\.[^.]*$//')
    
    # Compare the base versions
    if [ "$running_version" != "$installed_version" ]; then
        local message="System restart is required: running kernel ($running_version) differs from installed kernel ($installed_version).\n\nRestart with: sudo reboot"
        send_alert "reboot" "NOTICE: System Restart Required" "$message"
    fi
    
    # Check for pacman-hook that indicates restart needed
    if [ -f /var/run/reboot-required ] || [ -f /run/reboot-required ] || [ -f /var/run/need-reboot ]; then
        local message="System restart is required to complete software updates.\n\nRestart with: sudo reboot"
        send_alert "reboot" "NOTICE: System Restart Required" "$message"
    fi
}

# Check for disk I/O issues (requires iostat from sysstat package)
check_disk_io() {
    if command -v iostat &> /dev/null; then
        local high_io_disks=""
        local disk_stats=$(iostat -dx 1 2 | awk '/^[s|v]d|^nvme/ {print $1 " " $14}' | tail -n +2)
        
        while read -r disk util; do
            if [ "${util%.*}" -gt 90 ]; then
                high_io_disks+="$disk: ${util}% "
            fi
        done <<< "$disk_stats"
        
        if [ -n "$high_io_disks" ]; then
            local message="High disk I/O utilization detected:\n$high_io_disks\n\nThis may indicate disk performance issues."
            send_alert "diskio" "ALERT: High Disk I/O" "$message"
        fi
    fi
}

# Check for zombie processes
check_zombies() {
    local zombie_count=$(ps aux | grep -c '[d]efunct')
    
    if [ "$zombie_count" -gt 10 ]; then
        local zombie_details=$(ps aux | grep '[d]efunct')
        local message="High number of zombie processes detected: $zombie_count\n\nZombie processes:\n$zombie_details"
        send_alert "zombies" "ALERT: Excessive Zombie Processes" "$message"
    fi
}

# Check swap usage
check_swap() {
    local swap_info=$(free -m | grep "Swap:")
    local total_swap=$(echo "$swap_info" | awk '{print $2}')
    
    # Only check if swap is enabled
    if [ "$total_swap" -gt 0 ]; then
        local used_swap=$(echo "$swap_info" | awk '{print $3}')
        local swap_usage=$((used_swap * 100 / total_swap))
        
        if [ "$swap_usage" -gt 50 ]; then
            local message="High swap usage detected: ${swap_usage}% (${used_swap}MB/${total_swap}MB)\n\nThis may indicate memory pressure on the system."
            send_alert "swap" "ALERT: High Swap Usage - ${swap_usage}%" "$message"
        fi
    fi
}

# Check for any recent application crashes (Arch Linux)
check_app_crashes() {
    # Arch Linux uses systemd journal for system logs
    local crash_count=$(journalctl -p err --since="today" | grep -c "segfault\|general protection fault")
    
    if [ "$crash_count" -gt 0 ]; then
        local crash_details=$(journalctl -p err --since="today" | grep "segfault\|general protection fault" | tail -10)
        local message="Application crashes detected today: $crash_count\n\nRecent crash information:\n$crash_details"
        send_alert "crashes" "ALERT: Application Crashes Detected" "$message"
    fi
}

# Run all checks
check_cpu
check_memory
check_disk
check_load
check_network
check_restart_required
check_disk_io
check_zombies
check_swap
check_app_crashes

log_message "System monitoring scan completed"
exit 0
