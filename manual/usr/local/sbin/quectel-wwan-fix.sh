#!/bin/sh
# Keep the Quectel EM160R-GL (mhi_pci_generic, PCI 0000:08:00.0) alive across
# suspend/resume and cold boot on the X1 Carbon Gen 12.
#
# The blow-by-blow history of what was tried and what it broke now lives in
# dotfiles/docs/wwan.md. What survives here is the short list of invariants -
# every one of them cost a wedged modem to learn. Do not re-litigate them.
#
# I1 (2026-07-19) Never remove the PCI device before suspend. Yanking it
#    pre-suspend, even after `mmcli --disable`, corrupts the firmware into
#    "QMI protocol error (47): UnknownError" until a hard power cycle.
#
# I2 (2026-07-21) Never issue our own disconnect. ModemManager drops its sleep
#    inhibitor as soon as it *attempts* a disconnect; firing a second one at
#    the same MBIM channel races it and wedges the modem hard enough to need a
#    reboot. The pre hook only ever waits.
#
# I3 (2026-07-30) Unbind the driver before suspend, rebind after. mhi_pci_
#    suspend() returns -EBUSY from something below ModemManager's visibility
#    (no amount of waiting for MM/NM to go idle fixes it), which aborts the
#    whole suspend transition - 684 entry/exit cycles in 21h on 2026-07-19/20.
#    Unbinding means the kernel never calls the suspend hook at all. This is
#    NOT I1: the device stays on the bus, there is no re-enumeration.
#
# I4 (2026-07-31) Never rebind before the PCIe link has retrained. A probe on
#    a dead link reads 0xffffffff, fails MMIO setup, and drops the modem into
#    EDL/bootloader. wait_pci_config_ready() gates the rebind.
#
# I5 (2026-07-21, 2026-08-06) /sys/class/wwan/wwan0 existing does not mean the
#    modem works, and neither does MM saying "connected": the QMI/MBIM control
#    plane can report registered+connected while the PDN data session is dead
#    (100% loss to the modem's own gateway). Only a real packet test proves it,
#    and only `mmcli --reset` clears that particular wedge.
#
# I6 (2026-08-18) NetworkManager owns the connection; this script does not.
#    Its job is to hand NM a working device and then get out of the way. The
#    goal state is "NM reports $NMDEV activated", not "MM left disabled" - the
#    old script could not reach its own success criterion because nothing in
#    it ever asked NM to connect.
#
# I7 (2026-08-18) "disabled" is the *correct* modem state when WWAN is switched
#    off, and NM's switch is not the kernel's. `nmcli radio wwan off` persists
#    in /var/lib/NetworkManager/NetworkManager.state across reboots while the
#    kernel rfkill switch reads unblocked, so an rfkill-only check sees "on"
#    when NM has WWAN off. That is what happened from 2026-08-10 16:05 (uid
#    1000 turned WWAN off) onward: this script enabled the modem, NM put it
#    straight back to low power, the data-plane check could never pass, and
#    every single resume escalated into remove+rescan storms and firmware
#    resets against a radio that was off on purpose. Check NM's switch first.
#
# I8 (2026-08-18) One recovery at a time, and never across a suspend. The old
#    transient unit was named with $$, so a recovery that outlived its resume
#    kept doing remove+rescan while the *next* resume's recovery ran against
#    the same device (seen 2026-08-14 13:41 -> 14:07). Fixed unit name; the pre
#    hook stops it.
#
# I9 (2026-08-18) Destructive recovery is rate-limited. remove+rescan and
#    firmware reset are last resorts, not a retry loop. If one just happened
#    and did not help, doing it again on the next event does not help either -
#    it only thrashes the device. Back off and say so.
#
# Invoked three ways:
#   pre|post   systemd-sleep hook, via the symlink in
#              /usr/lib/systemd/system-sleep/quectel-wwan-suspend.sh
#   boot       wwan-modem-fix.service at startup
#   recover    the transient unit started by post (never called directly by
#              systemd-sleep - see recover_in_background)
#   check      one-screen diagnosis, for humans

DEV=0000:08:00.0
DRIVER=mhi-pci-generic
NMDEV=wwan0mbim0          # NM's device name (the MBIM control port)
KDEV=wwan0                # the kernel network interface underneath it
TAG=quectel-wwan-fix
RECOVER_UNIT=quectel-wwan-recover
STAMP=/run/quectel-wwan-fix.hard-recovery
HARD_COOLDOWN=900         # seconds between destructive recoveries (I9)
PING_TARGET=1.1.1.1       # anycast, not carrier- or DNS-dependent

log() { logger -t "$TAG" "$1"; }

# --- state queries ----------------------------------------------------------

is_healthy() { [ -e /sys/class/wwan/wwan0 ]; }

is_bound() { [ -e "/sys/bus/pci/devices/$DEV/driver" ]; }

mm_state() {
    timeout 5 mmcli -m any --output-keyvalue 2>/dev/null |
        grep '^modem\.generic\.state ' | awk -F': ' '{print $2}'
}

nm_state() {
    timeout 5 nmcli -g GENERAL.STATE device show "$NMDEV" 2>/dev/null | cut -d' ' -f1
}

nm_connected() { [ "$(nm_state)" = "100" ]; }

nm_idle() {
    case "$(nm_state)" in
        ""|20|30) return 0 ;;   # gone, unavailable, or disconnected
        *) return 1 ;;
    esac
}

mm_idle() {
    case "$(mm_state)" in
        connected|connecting|disconnecting) return 1 ;;
        *) return 0 ;;
    esac
}

# I7: NM's WWAN switch is the authority on whether the radio is meant to be on.
# It is persisted separately from kernel rfkill and survives reboots. If NM is
# not answering we deliberately fall through to "not off on purpose", so a dead
# NM never silently disables recovery.
nm_wwan_enabled() {
    local sw
    sw=$(timeout 5 nmcli -t -f WWAN radio 2>/dev/null)
    [ -z "$sw" ] && return 0
    [ "$sw" = "enabled" ]
}

rfkill_blocked() { rfkill list wwan 2>/dev/null | grep -q 'Soft blocked: yes'; }

# Sets OFF_REASON for the caller's log line.
wwan_off_on_purpose() {
    if rfkill_blocked; then
        OFF_REASON="rfkill soft block"
        return 0
    fi
    if ! nm_wwan_enabled; then
        OFF_REASON="NetworkManager WWAN switch off - turn it back on with 'nmcli radio wwan on'"
        return 0
    fi
    return 1
}

# --- waiting ----------------------------------------------------------------

# poll <timeout-seconds> <interval-seconds> <predicate...>
poll() {
    local timeout=$1 interval=$2 elapsed=0
    shift 2
    while :; do
        "$@" && return 0
        [ "$elapsed" -ge "$timeout" ] && return 1
        sleep "$interval"
        elapsed=$((elapsed + interval))
    done
}

wait_healthy()      { poll "$1" 2 is_healthy; }
wait_nm_connected() { poll "$1" 2 nm_connected; }
wait_nm_idle()      { poll "$1" 1 nm_idle; }
wait_mm_idle()      { poll "$1" 1 mm_idle; }

# I4: the device's config space answers even while unbound, independently of
# the driver, so this is the one honest signal that the link is back.
wait_pci_config_ready() {
    local deadline=$1 vid i=0
    while [ "$i" -lt $((deadline * 5)) ]; do
        vid=$(od -An -tx1 -N4 "/sys/bus/pci/devices/$DEV/config" 2>/dev/null | tr -d ' \n')
        [ -n "$vid" ] && [ "$vid" != "ffffffff" ] && return 0
        sleep 0.2
        i=$((i + 1))
    done
    return 1
}

# I5: a real packet test. Retried, because the route is installed
# asynchronously by 99-wwan-fix-route once NM fires its "up" event.
ping_ok() {
    ip -4 addr show dev "$KDEV" 2>/dev/null | grep -q 'inet ' || return 1
    ping -I "$KDEV" -c 2 -W 2 "$PING_TARGET" >/dev/null 2>&1
}

data_plane_ok() { poll "${1:-12}" 3 ping_ok; }

# --- actions ----------------------------------------------------------------

unbind_driver() {
    is_bound && echo "$DEV" > "/sys/bus/pci/drivers/$DRIVER/unbind"
}

bind_driver() {
    is_bound || echo "$DEV" > "/sys/bus/pci/drivers/$DRIVER/bind"
}

remove_device() {
    [ -e "/sys/bus/pci/devices/$DEV" ] && echo 1 > "/sys/bus/pci/devices/$DEV/remove"
}

rescan() { echo 1 > /sys/bus/pci/rescan; }

# I6: the ladder, gentlest rung first. NM and MM get to do their own job before
# we touch anything; we only intervene where they have demonstrably stopped.
reach_connected() {
    local out

    wait_healthy 30 || { log "no wwan0 device node"; return 1; }
    wait_nm_connected 60 && return 0

    case "$(mm_state)" in
        ""|disabled)
            if ! out=$(timeout 15 mmcli -m any -e 2>&1); then
                log "direct enable failed: $out"
                return 1
            fi
            log "modem was disabled, enabled it directly"
            wait_nm_connected 45 && return 0
            ;;
    esac

    log "modem is '$(mm_state)' but NM has not activated $NMDEV, asking NM to connect"
    timeout 30 nmcli device connect "$NMDEV" >/dev/null 2>&1
    wait_nm_connected 45
}

# I1/I3: remove+rescan is the only thing that clears the error-47 wedge, but it
# is a full re-enumeration - last resort, never pre-suspend, never in a loop.
remove_rescan() {
    log "PCI remove+rescan"
    remove_device
    sleep 2
    rescan
    wait_healthy 30 || return 1
    reach_connected
}

# I5: one level past remove+rescan - the only thing that clears a live control
# plane sitting on top of a dead PDN session. MM re-enumerates the modem index
# across a reset, which is why everything here goes through `mmcli -m any`.
reset_modem() {
    log "resetting modem firmware"
    timeout 30 mmcli -m any --reset >/dev/null 2>&1
    sleep 5
    wait_healthy 30 || return 1
    reach_connected
}

# I9
hard_recovery_allowed() {
    local last now
    [ -f "$STAMP" ] || return 0
    last=$(cat "$STAMP" 2>/dev/null)
    [ -n "$last" ] || return 0
    now=$(date +%s)
    [ $((now - last)) -ge "$HARD_COOLDOWN" ]
}

mark_hard_recovery() { date +%s > "$STAMP"; }

# --- the state machine ------------------------------------------------------

do_recovery() {
    local ctx=$1

    if wwan_off_on_purpose; then
        log "$ctx: WWAN is off on purpose ($OFF_REASON) - leaving the modem alone"
        return 0
    fi

    if reach_connected && data_plane_ok 12; then
        log "$ctx: connected, data plane verified"
        return 0
    fi

    if ! hard_recovery_allowed; then
        log "$ctx: modem unusable, but the last destructive recovery was under ${HARD_COOLDOWN}s ago and did not help - backing off instead of thrashing the device. Run 'quectel-wwan-fix.sh check'."
        return 1
    fi
    mark_hard_recovery

    if nm_connected; then
        # I5: control plane fine, data plane dead.
        log "$ctx: NM says connected but no data - escalating to firmware reset"
        reset_modem
    else
        log "$ctx: modem never reached connected - escalating to remove+rescan"
        remove_rescan
    fi

    if data_plane_ok 12; then
        log "$ctx: recovered"
        return 0
    fi

    log "$ctx: still unusable after destructive recovery - giving up until the next boot/resume"
    return 1
}

# I8: a genuinely detached, single-instance recovery. `(...) & disown` is not
# enough: disown stops the SIGHUP but leaves the child in
# systemd-suspend.service's cgroup, and that unit has KillMode=control-group,
# so everything in it dies the moment the post hook returns (confirmed live
# 2026-07-30 - the old disowned subshell never ran at all). The fixed unit name
# is what keeps two recoveries from running at once.
recover_in_background() {
    systemctl stop "$RECOVER_UNIT.service" >/dev/null 2>&1
    systemd-run --quiet --collect --unit="$RECOVER_UNIT" \
        --property=RuntimeMaxSec=600 \
        /usr/local/sbin/quectel-wwan-fix.sh recover
}

# --- entry points -----------------------------------------------------------

case "$1" in
    pre)
        # I8: never let a recovery run into a suspend.
        systemctl stop "$RECOVER_UNIT.service" >/dev/null 2>&1
        # I2: only ever wait. Neither of these is proof the MHI ring has
        # drained (I3 is what actually fixes that) - they just avoid unbinding
        # in the middle of an active session.
        wait_nm_idle 8 ||
            log "pre-suspend: NM still busy after 8s, continuing"
        wait_mm_idle 10 ||
            log "pre-suspend: modem bearer still '$(mm_state)' after 10s, continuing"
        sleep 2
        log "pre-suspend: unbinding $DRIVER"
        unbind_driver
        ;;
    post)
        # A recovery interrupted by I8's stop can leave the device off the bus.
        if [ ! -e "/sys/bus/pci/devices/$DEV" ]; then
            log "post-resume: PCI device missing (interrupted recovery?) - rescanning"
            rescan
            sleep 2
        fi
        wait_pci_config_ready 5 ||
            log "post-resume: PCI config space still not answering after 5s, rebinding anyway"
        log "post-resume: rebinding $DRIVER"
        bind_driver
        recover_in_background
        ;;
    recover)
        do_recovery resume
        ;;
    boot)
        do_recovery boot
        ;;
    check)
        printf 'NM WWAN switch : %s\n' "$(nmcli -t -f WWAN radio 2>/dev/null)"
        printf 'rfkill wwan    : %s\n' "$(rfkill_blocked && echo 'SOFT BLOCKED' || echo unblocked)"
        printf 'PCI driver     : %s\n' "$(is_bound && echo bound || echo UNBOUND)"
        printf 'wwan0 node     : %s\n' "$(is_healthy && echo present || echo MISSING)"
        printf 'ModemManager   : %s\n' "$(mm_state)"
        printf 'NM device      : %s\n' "$(timeout 5 nmcli -g GENERAL.STATE device show "$NMDEV" 2>/dev/null)"
        printf 'address        : %s\n' "$(ip -4 -br addr show dev "$KDEV" 2>/dev/null)"
        printf 'data plane     : %s\n' "$(ping_ok && echo ok || echo DEAD)"
        if [ -f "$STAMP" ]; then
            printf 'last hard fix  : %ss ago\n' "$(( $(date +%s) - $(cat "$STAMP") ))"
        fi
        if wwan_off_on_purpose; then
            printf '\nWWAN is off on purpose: %s\n' "$OFF_REASON"
        fi
        ;;
    *)
        echo "usage: ${0##*/} pre|post|boot|recover|check" >&2
        exit 2
        ;;
esac
