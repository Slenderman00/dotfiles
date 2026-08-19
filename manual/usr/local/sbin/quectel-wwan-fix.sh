#!/bin/bash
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
# I4 (2026-07-31, rewritten 2026-08-19) Rebinding on a cold link drops the
#    modem into the bootloader. The probe's first MMIO read returns 0xffffffff
#    ("CHDB offset: 0xffffffff is out of range" / "Error configuring MMIO
#    registers" / "MHI did not enter READY state"), and the modem falls back to
#    PBL. Config space is NOT a sufficient gate for this: it answers over the
#    link long before the endpoint's BARs are live, which is why every single
#    post-resume rebind from 2026-07-31 to 2026-08-19 hit the fault anyway and
#    the ladder below ran on literally every resume. The gate is a settle delay
#    plus verification: bind, watch for the MMIO fault, and on failure unbind
#    and rebind with a longer settle. See I12 - that retry is free.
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
# I9 (2026-08-18, narrowed 2026-08-19) Rate-limit *escalation across events*,
#    not the steps within one recovery. The 2026-08-10..18 storms were pointless
#    because the radio was off on purpose (I7) - that was evidence for I7, not
#    evidence that a repeated reset never works. Taken as the latter it did real
#    damage: the 2026-08-18 rewrite cut recovery to a single destructive cycle,
#    and the hardware has never once recovered in one (see I11). The cooldown
#    now gates one do_recovery() per $HARD_COOLDOWN; cycles *inside* a recovery
#    are bounded by their own try counts.
#
# I10 (2026-08-19) NEVER remove the endpoint from the bus. `echo 1 > .../remove`
#    is a one-way door on this machine. The root port 00:1c.6 has no hotplug
#    controller and reset_method=pm, so once bus 08 is empty the port drops to
#    D3cold and `echo 1 > /sys/bus/pci/rescan` can never reach the device again
#    - not via rfkill, not via power/control=on, not via anything else exposed
#    at runtime. Confirmed the hard way on 2026-08-19: one remove+rescan by the
#    script stranded the modem off the bus for the rest of the boot. Recovery
#    goes through the *parent port*, which is always re-enumerable from bus 0:
#    secondary bus reset (PERST# to the M.2 device) then rescan the bridge.
#
# I11 (2026-08-19) One reset cycle is never enough, and re-enumeration cannot
#    fix a bootloader. Across the whole journal: 20 first attempts, 0 successes;
#    17 second attempts, 17 successes. The first cycle re-enumerates the device
#    under its EDL identity (17cb:0304 "qcom-sdx24"), which is what clears the
#    wedge; the second brings it back as 1eac:100d with ports attached. But a
#    modem already sitting in PBL ("No firmware image defined or !sbl_size ||
#    !seg_len") is a firmware-load problem, not an enumeration problem - reset
#    it if it is on the bus, and never remove it (I10), because removing it is
#    exactly how 2026-08-19 turned a bad resume into a cold-boot-only recovery.
#
# I12 (2026-08-19) Unbind/rebind is free; use it before anything else. It does
#    not re-enumerate, cannot strand the device, and is the correct response to
#    the I4 MMIO fault. The old code treated a failed probe as grounds for
#    destructive escalation, which is how a 2-second retry became a PCI remove.
#
# I13 (2026-08-19) The D0 pin on the root port is strictly scoped to a running
#    recovery and must never survive into a suspend. Pinning 00:1c.6 in D0
#    permanently broke suspend and tanked WiFi throughput via RF coex - that is
#    why 99-disable-em160-rp-wakeup.rules disables PME wakeup instead. But the
#    pin is also the only thing keeping an empty bus 08 reachable (I10), so a
#    failed recovery deliberately leaves it held; the pre hook releases it.
#
# Invoked three ways:
#   pre|post   systemd-sleep hook, via the symlink in
#              /usr/lib/systemd/system-sleep/quectel-wwan-suspend.sh
#   boot       wwan-modem-fix.service at startup
#   recover    the transient unit started by post (never called directly by
#              systemd-sleep - see recover_in_background)
#   check      one-screen diagnosis, for humans

DEV=0000:08:00.0
PORT=0000:00:1c.6         # the root port DEV sits behind; recovery goes here (I10)
DRIVER=mhi-pci-generic
NMDEV=wwan0mbim0          # NM's device name (the MBIM control port)
KDEV=wwan0                # the kernel network interface underneath it
TAG=quectel-wwan-fix
RECOVER_UNIT=quectel-wwan-recover
STAMP=/run/quectel-wwan-fix.hard-recovery
HARD_COOLDOWN=900         # seconds between recoveries that reset the link (I9)
PING_TARGET=1.1.1.1       # anycast, not carrier- or DNS-dependent

DEVPATH=/sys/bus/pci/devices/$DEV
PORTPATH=/sys/bus/pci/devices/$PORT

BIND_TRIES=3              # I4/I12: cheap, non-destructive
LINK_TRIES=3              # I11: the hardware has never recovered in one
EDL_ID=17cb:0304          # qcom-sdx24 bootloader identity

log() { logger -t "$TAG" "$1"; }

# --- state queries ----------------------------------------------------------

is_healthy() { [ -e /sys/class/wwan/wwan0 ]; }

is_bound() { [ -e "$DEVPATH/driver" ]; }

dev_present() { [ -e "$DEVPATH" ]; }

dev_id() {
    if [ -r "$DEVPATH/vendor" ] && [ -r "$DEVPATH/device" ]; then
        printf '%s:%s' "$(cut -c3- <"$DEVPATH/vendor")" "$(cut -c3- <"$DEVPATH/device")"
    else
        printf 'absent'
    fi
}

port_power_state() { cat "$PORTPATH/power_state" 2>/dev/null; }

# I11: PBL/bootloader. Either the device re-enumerated under the EDL identity,
# or it kept its own ID but the MHI stack could not hand it a firmware image.
# Both mean "the modem is not going to come up by being enumerated again".
in_bootloader() {
    [ "$(dev_id)" = "$EDL_ID" ] && return 0
    dev_present || return 1
    is_healthy && return 1
    journalctl -k -q --since "-3 min" 2>/dev/null |
        grep -q 'No firmware image defined'
}

# I4: the specific cold-link probe failure, since a given epoch second.
mhi_probe_failed() {
    journalctl -k -q --since "@$1" 2>/dev/null |
        grep -qE 'Error configuring MMIO registers|MHI did not enter READY state'
}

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
wait_dev_present()  { poll "$1" 1 dev_present; }

# I4: config space answering means the link carries transactions. It does NOT
# mean the endpoint's BARs are live - that is what the settle in bind_modem()
# is for. Kept as a floor, not as the gate it used to be mistaken for.
wait_pci_config_ready() {
    local deadline=$1 vid i=0
    while [ "$i" -lt $((deadline * 5)) ]; do
        vid=$(od -An -tx1 -N4 "$DEVPATH/config" 2>/dev/null | tr -d ' \n')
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

# --- driver bind/unbind (I12: free, never strands anything) -----------------

unbind_driver() {
    is_bound && echo "$DEV" > "/sys/bus/pci/drivers/$DRIVER/unbind" 2>/dev/null
    return 0
}

bind_driver() {
    is_bound || echo "$DEV" > "/sys/bus/pci/drivers/$DRIVER/bind" 2>/dev/null
    return 0
}

# bind_modem [tries] - default $BIND_TRIES.
#
# I4 + I12: bind, then verify the probe actually got MMIO. On the cold-link
# fault, unbind and retry with a longer settle instead of escalating - this is
# the fix for the fault the old config-space gate never actually caught. The
# post hook passes 1 because it runs inside systemd-sleep and blocks the resume
# transition; the background recovery does the patient version.
bind_modem() {
    local tries=${1:-$BIND_TRIES} try settle=2 t0

    dev_present || { log "bind: $DEV is not on the bus"; return 1; }

    for try in $(seq 1 "$tries"); do
        wait_pci_config_ready 5 ||
            log "bind attempt $try/$tries: PCI config space still not answering after 5s, continuing anyway"
        sleep "$settle"

        t0=$(date +%s)
        bind_driver
        wait_healthy 12 && return 0

        if mhi_probe_failed "$t0"; then
            log "bind attempt $try/$tries: MHI probe hit the cold-link MMIO fault, unbinding and retrying with a ${settle}s -> $((settle * 2))s settle"
            unbind_driver
            settle=$((settle * 2))
            continue
        fi

        # Bound, no MMIO fault, but no wwan0 - not something a rebind fixes.
        log "bind attempt $try/$tries: bound without an MMIO fault but no wwan0 appeared"
        return 1
    done

    [ "$tries" -gt 1 ] && log "bind: $tries attempts all hit the MMIO fault"
    return 1
}

# --- link recovery through the parent port (I10) ----------------------------

# I13: scoped, and never carried into a suspend.
port_hold_awake() { echo on > "$PORTPATH/power/control" 2>/dev/null; return 0; }
port_release()    { echo auto > "$PORTPATH/power/control" 2>/dev/null; return 0; }

port_rescan() { echo 1 > "$PORTPATH/rescan" 2>/dev/null; return 0; }

# Secondary bus reset: drives PERST# at the M.2 device. This is the strongest
# thing available at runtime and, unlike a device remove, it cannot strand the
# endpoint - the port stays enumerated from bus 0 no matter what happens.
port_bus_reset() {
    [ -w "$PORTPATH/reset_subordinate" ] || return 1
    echo 1 > "$PORTPATH/reset_subordinate" 2>/dev/null
    return 0
}

# I10/I11: the replacement for the old remove+rescan. Never removes $DEV.
recover_link() {
    local try

    port_hold_awake

    for try in $(seq 1 "$LINK_TRIES"); do
        log "link recovery $try/$LINK_TRIES: secondary bus reset on $PORT"
        unbind_driver

        if ! port_bus_reset; then
            log "link recovery: $PORT has no writable reset_subordinate, falling back to a bridge rescan"
        fi
        sleep 2
        port_rescan
        wait_dev_present 8 || {
            log "link recovery $try/$LINK_TRIES: $DEV did not re-enumerate"
            continue
        }

        # I11: the first cycle usually brings it back as the bootloader. That
        # is progress, not success - go round again rather than binding it.
        if [ "$(dev_id)" = "$EDL_ID" ]; then
            log "link recovery $try/$LINK_TRIES: came back as the bootloader ($EDL_ID), cycling again"
            continue
        fi

        if bind_modem 2; then
            log "link recovery $try/$LINK_TRIES: modem back as $(dev_id)"
            port_release
            return 0
        fi
    done

    # I13: deliberately still held. Releasing here lets the port drop to D3cold
    # and takes bus 08 out of reach for the rest of the boot (I10). The pre
    # hook releases it before suspend.
    log "link recovery exhausted after $LINK_TRIES cycles - holding $PORT in D0 so the device stays reachable"
    return 1
}

# --- the ladder -------------------------------------------------------------

# I6: gentlest rung first. NM and MM get to do their own job before we touch
# anything; we only intervene where they have demonstrably stopped.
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

# I5: the only thing that clears a live control plane sitting on top of a dead
# PDN session. MM re-enumerates the modem index across a reset, which is why
# everything here goes through `mmcli -m any`.
reset_modem() {
    log "resetting modem firmware"
    timeout 30 mmcli -m any --reset >/dev/null 2>&1
    sleep 5
    wait_healthy 30 || return 1
    reach_connected
}

# I9: one recovery per cooldown, not one cycle per cooldown.
hard_recovery_allowed() {
    local last now
    [ -f "$STAMP" ] || return 0
    last=$(cat "$STAMP" 2>/dev/null)
    [ -n "$last" ] || return 0
    now=$(date +%s)
    [ $((now - last)) -ge "$HARD_COOLDOWN" ]
}

mark_hard_recovery() { date +%s > "$STAMP"; }

do_recovery() {
    local ctx=$1

    if wwan_off_on_purpose; then
        log "$ctx: WWAN is off on purpose ($OFF_REASON) - leaving the modem alone"
        return 0
    fi

    # I12: a stuck driver bind is free to retry and needs no cooldown.
    if dev_present && ! is_healthy && ! in_bootloader; then
        bind_modem >/dev/null 2>&1
    fi

    # Only worth walking the ladder if there is a device to walk it against -
    # reach_connected() would otherwise burn 30s waiting for a wwan0 that
    # cannot appear.
    if dev_present && reach_connected && data_plane_ok 12; then
        log "$ctx: connected, data plane verified"
        return 0
    fi

    # I11: PBL is a firmware-load state. Resetting the link is worth one shot
    # because PERST# is a real reset, but it must never turn into a remove.
    if in_bootloader; then
        log "$ctx: modem is in PBL/bootloader (id $(dev_id)) - this is a firmware-load state, not an enumeration one"
    fi

    if ! hard_recovery_allowed; then
        log "$ctx: modem unusable, but the last link recovery was under ${HARD_COOLDOWN}s ago and did not help - backing off instead of thrashing the device. Run 'quectel-wwan-fix.sh check'."
        return 1
    fi
    mark_hard_recovery

    if nm_connected; then
        # I5: control plane fine, data plane dead.
        log "$ctx: NM says connected but no data - escalating to firmware reset"
        reset_modem
    else
        if ! dev_present; then
            log "$ctx: $DEV is off the bus - recovering the link through $PORT"
        else
            log "$ctx: modem never reached connected - resetting the link through $PORT"
        fi
        recover_link && reach_connected
    fi

    if data_plane_ok 12; then
        log "$ctx: recovered"
        return 0
    fi

    if ! dev_present; then
        log "$ctx: $DEV is still off the bus after link recovery. Nothing at runtime reaches it from here - this needs a cold power cycle (not a reboot; the M.2 rail stays up across one)."
    else
        log "$ctx: still unusable after link recovery - giving up until the next boot/resume"
    fi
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
        # I13: and never carry the D0 pin into one either.
        port_release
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
        # I10: if a previous recovery left the device off the bus, the port is
        # the only way back - and it has to be awake before the rescan.
        if ! dev_present; then
            log "post-resume: $DEV missing - waking $PORT and rescanning the bridge"
            port_hold_awake
            port_rescan
            wait_dev_present 8 || log "post-resume: $DEV still absent after a bridge rescan"
        fi
        log "post-resume: rebinding $DRIVER"
        # One attempt only - this hook blocks the resume transition.
        bind_modem 1 || log "post-resume: rebind did not produce wwan0, leaving it to the recovery"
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
        printf 'root port %s\n' "$PORT"
        printf '  power state  : %s%s\n' "$(port_power_state)" \
            "$([ "$(cat "$PORTPATH/power/control" 2>/dev/null)" = on ] && echo ' (held awake by a recovery)')"
        printf '  bus 08       : %s\n' "$(dev_present && echo populated || echo EMPTY)"
        printf 'PCI device     : %s\n' "$(dev_id)"
        printf 'PCI driver     : %s\n' "$(is_bound && echo bound || echo UNBOUND)"
        printf 'wwan0 node     : %s\n' "$(is_healthy && echo present || echo MISSING)"
        printf 'ModemManager   : %s\n' "$(mm_state)"
        printf 'NM device      : %s\n' "$(timeout 5 nmcli -g GENERAL.STATE device show "$NMDEV" 2>/dev/null)"
        printf 'address        : %s\n' "$(ip -4 -br addr show dev "$KDEV" 2>/dev/null)"
        printf 'data plane     : %s\n' "$(ping_ok && echo ok || echo DEAD)"
        if [ -f "$STAMP" ]; then
            printf 'last link fix  : %ss ago\n' "$(( $(date +%s) - $(cat "$STAMP") ))"
        fi
        if in_bootloader; then
            printf '\nModem is in PBL/bootloader - a firmware-load state. Re-enumeration\n'
            printf 'does not fix this; it needs a cold power cycle.\n'
        fi
        if ! dev_present; then
            printf '\n%s is not on the bus. If the root port is not held awake it has\n' "$DEV"
            printf 'dropped to D3cold and nothing at runtime can reach bus 08 (I10).\n'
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
