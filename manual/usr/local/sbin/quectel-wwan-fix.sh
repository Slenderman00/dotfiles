#!/bin/sh
# Recover the Quectel EM160R-GL (mhi_pci_generic, PCI 0000:08:00.0) after
# suspend/resume and cold boot.
#
# History: this used to gracefully disconnect via ModemManager and force a
# full PCI remove before suspend, then rescan after. In practice, yanking
# the PCI device pre-suspend (even after mmcli --disable) corrupts the
# modem firmware into a state where QMI refuses to re-enable
# ("QMI protocol error (47): UnknownError") until a hard power cycle -
# worse than the problem it was solving. So this script never touches the
# PCI device pre-suspend.
#
# 2026-07-21: root cause of the actual "keeps waking/won't sleep" loop
# found. It's not a wake-source issue (disabling wakeup on the root port
# in 99-disable-em160-rp-wakeup.rules doesn't touch this). At the moment
# suspend is requested, NetworkManager's GSM connection is often still
# mid-activation ("prepare"/"deactivating"). ModemManager's own sleep
# monitor drops its inhibitor as soon as it *attempts* a disconnect,
# without confirming it actually completed (seen in logs: "failed to
# disconnect modem: ... Object does not exist" immediately followed by
# "ready to sleep; dropping inhibitor"). That leaves the MHI channel
# mid-transaction when the kernel freezes tasks, so mhi_pci_suspend()
# returns -EBUSY, the whole suspend transition aborts, and the box never
# actually sleeps - it just spins entry/exit every ~30s (684 times over
# 21h on 2026-07-19/20).
#
# First attempt at a fix had pre) call `nmcli device disconnect` itself.
# That was wrong: ModemManager is *already* issuing its own disconnect at
# the same moment, and firing a second independent disconnect at the same
# MBIM channel raced it, which kept the modem from reaching M3 cleanly and
# wedged it hard enough on the next resume that even remove+rescan
# couldn't bring it back (needed a reboot). Do NOT call nmcli/mmcli
# disconnect from here again. pre) only *waits* for MM's own in-flight
# teardown to land, without adding a second one.
#
# Invoked two ways:
#  - As a systemd-sleep hook (symlinked into
#    /usr/lib/systemd/system-sleep/), called automatically with
#    $1=pre|post around suspend/hibernate.
#  - As wwan-modem-fix.service's ExecStart at boot, called with $1=boot.
#    (Boot-only: do NOT wire this into suspend/hibernate/hybrid-sleep
#    target.wants - the unhealthy branch below does a live PCI remove,
#    which must never run mid-suspend.)
#
# 2026-07-21 (2nd finding, same day): is_healthy only checks that the
# wwan0 sysfs node exists, which happens as soon as the MHI channels come
# up - before the Quectel firmware is actually ready to answer QMI. After
# a remove+rescan, ModemManager races in immediately, tries to enable the
# modem too early, and gets "QMI protocol error (47): UnknownError" on
# the operating-mode-set. MM does not retry on its own, so the modem is
# left sitting in state=disabled/power-state=off indefinitely - "healthy"
# sysfs-wise but dead to ModemManager/NetworkManager. mmcli -e and
# mmcli --reset both fail with the same error 47 once it's wedged like
# this; only a fresh remove+rescan clears it. So healthiness now also
# requires MM to get the modem past "disabled" within a grace window;
# if it doesn't, escalate to remove+rescan same as the sysfs-not-healthy
# case.
#
# 2026-07-30: since the 2026-07-25 upgrade (kernel 7.1.4 + NetworkManager
# 1.56.1 -> 1.58.0), wait_mm_enabled has been timing out on nearly every
# boot/resume, tripping the "still not enabled" escalation to remove+rescan
# constantly - which itself often then fails too (see boot log 07-26
# onward). Turns out the modem was never actually wedged: `mmcli -m any -e`
# brings it straight to registered/home/attached every time, instantly.
# What changed is that NetworkManager stopped proactively calling that
# enable itself once MM reports 'disabled' - nothing NM-side ever nudges
# it anymore, so wait_mm_enabled just sits there watching nothing happen.
# (NM still won't pick up the resulting connection afterwards either - that
# half needs a NetworkManager restart, which looks like an NM-side bug
# outside what this script can fix - but getting MM itself out of
# 'disabled' is real progress and is cheap/safe to try before reaching for
# remove+rescan.)
# ensure_enabled() below tries a direct `mmcli -e` first; only if that
# genuinely fails do callers fall through to the disruptive remove+rescan
# path.
#
# Important: 'disabled' also means exactly what it says when you've
# rfkill-blocked WWAN yourself (airplane mode, power saving, whatever).
# wwan_radio_blocked() checks that first and, if soft-blocked, skips
# recovery entirely - this script must never force the modem back on
# against an intentional rfkill block, and must never remove+rescan a
# device you deliberately turned off.
#
# 2026-07-30 (2nd change, same day): the pre) wait was still letting
# mhi_pci_suspend() see an in-flight MHI transaction and return -EBUSY,
# aborting suspend entirely - confirmed live (08:20 suspend attempt,
# same failure signature as the original 07-19/07-20 bug, and the
# NetworkManager 1.58.0 upgrade probably makes MM's own teardown timing
# less predictable than when this was first tuned). NM's nm_state going
# idle/disconnected is not proof the modem's own bearer teardown - and the
# MHI ring under it - has actually finished; it can flip before that's
# true. wait_mm_idle polls ModemManager's own state directly as a second,
# closer-to-the-transport check. Still *only* waits/polls - see the
# 2026-07-21 lesson above on why this must never fire its own disconnect.
#
# 2026-07-30 (3rd change, same day): wait_mm_idle didn't help either -
# confirmed live that mhi_pci_suspend() still returns -EBUSY even with the
# modem fully `mmcli -d` disabled (state=disabled) before suspend, failing
# in under a second, same as always. So the busy condition has nothing to
# do with ModemManager/NetworkManager state at all - waiting on either was
# always solving the wrong layer. It's something below MM's visibility
# (likely periodic radio/signal-quality polling or GNSS traffic keeping
# the MHI channel active) that only the kernel side can see.
# No module parameter exists to disable mhi_pci_generic's suspend hook
# (checked `modinfo mhi_pci_generic` - no parm: entries), and PCI wakeup
# is already disabled on this device (power/wakeup: disabled), so it's
# not a wake-source race either.
# The only thing that actually worked, tested live: unbinding the
# mhi-pci-generic driver from the PCI device before suspend, so the
# kernel never calls mhi_pci_suspend() at all, then rebinding after
# resume (which re-probes the device fresh, same codepath as boot/
# remove+rescan, so ensure_enabled's existing recovery handles it).
# This is NOT the same as the PCI *remove* the 2026-07-19 header history
# warns off - remove tears the device off the bus and forces full
# re-enumeration, which is what corrupted the firmware before; unbind
# only detaches the driver while the device stays present on the bus, no
# re-enumeration. But it's only been verified once, with the modem idle/
# disabled beforehand - not under an active data session - so the
# existing wait_idle/wait_mm_idle settle sequence stays in front of the
# unbind as extra insurance, not removed.
#
# 2026-07-31: the unbind/rebind trick fixed the suspend-time -EBUSY, but
# introduced a new post-resume failure: bind_driver() in post) fired
# immediately, before the PCIe link had actually retrained after resume.
# The probe's first MMIO read landed on a link that wasn't there yet -
# "CHDB offset: 0xffffffff is out of range" / "Error configuring MMIO
# registers" / "MHI did not enter READY state" - which cascades into the
# modem dropping to EDL/bootloader (qcom-sdx24 identity, tries to push
# prog_firehose_sdx24.mbn) and needing a full remove+rescan to recover.
# wait_pci_config_ready() polls the device's own config space (present
# even while unbound, independent of the driver) until it answers with a
# real vendor:device ID instead of all-ones, so bind_driver() only runs
# once the link is actually back.
#
# 2026-08-06: found a failure mode none of the above catches. A resume at
# 08:33 hit the remove+rescan escalation and it genuinely failed ("modem
# still not enabled after resume + remove+rescan retry", script exited 1,
# gave up). A later full reboot then brought the modem's control plane
# back looking perfectly healthy - registered home, strong signal (-59
# dBm RSSI), MM state connected - and both is_healthy and ensure_enabled
# agreed. But zero data actually passed: 100% ping loss even to the
# modem's own point-to-point gateway, TCP connects timed out. A plain
# bearer cycle (nmcli down/up, same mechanism ensure_enabled/recover_cycle
# use) got a fresh IP and still didn't fix it. Only `mmcli --reset` - a
# full QMI/MBIM firmware reset, not just an NM/MM reconnect - cleared it;
# the modem re-enumerated under a new ModemManager index (modem0 ->
# modem1) and passed real traffic within seconds.
# Root cause: is_healthy/ensure_enabled only ever checked that MM's state
# left "disabled" - they have no way to see that the QMI/MBIM control
# plane can report registered/connected while the underlying PDN data
# session is still dead. data_plane_ok() closes that gap with a real
# packet test; reset_modem() is the escalation once ensure_enabled or
# recover_cycle report success but data_plane_ok still fails. Since
# ModemManager re-enumerates the modem index on reset, everything here
# already goes through `mmcli -m any`, so no index caching to worry about.
#
# 2026-08-06 (2nd finding, same day): journal history (Aug 2-6) shows the
# error-47 wedge from the 2026-07-21 note above is *common* - roughly half
# of all resumes trip the "not enabled" escalation - and recover_cycle's
# single remove+rescan attempt only actually clears it on about half of
# those (8 of the last 13 escalations in the logs just gave up with "still
# not enabled after resume + remove+rescan retry" and exited 1, leaving
# the modem dead until the next lucky suspend/resume cycle or a manual
# fix). There's nothing wrong with remove+rescan as the mechanism - the
# 2026-07-21 note already established it's the only thing that clears
# error 47 - it just isn't reliable enough as a single shot, probably
# because the freshly-rescanned firmware doesn't always finish its own
# boot/attach in time for the first ensure_enabled attempt right after.
# recover_cycle_retrying() below retries the whole remove+rescan+enable
# cycle with backoff instead of giving up after one attempt, so the modem
# doesn't need a human to notice and re-run this by hand.
DEV=0000:08:00.0
DRIVER=mhi-pci-generic
NMDEV=wwan0mbim0
TAG=quectel-wwan-fix

log() { logger -t "$TAG" "$1"; }

is_healthy() { [ -e /sys/class/wwan/wwan0 ]; }

is_bound() { [ -e "/sys/bus/pci/devices/$DEV/driver" ]; }

# Detach the driver so the kernel never calls mhi_pci_suspend() - see the
# 2026-07-30 (3rd change) header note for why this, and not remove, is
# the one that actually fixed suspend.
unbind_driver() {
    is_bound && echo "$DEV" > "/sys/bus/pci/drivers/$DRIVER/unbind"
}

bind_driver() {
    is_bound || echo "$DEV" > "/sys/bus/pci/drivers/$DRIVER/bind"
}

wait_pci_config_ready() {
    local vid
    for _ in $(seq 1 "$1"); do
        vid=$(od -An -tx1 -N4 "/sys/bus/pci/devices/$DEV/config" 2>/dev/null | tr -d ' \n')
        [ -n "$vid" ] && [ "$vid" != "ffffffff" ] && return 0
        sleep 0.2
    done
    return 1
}

wait_healthy() {
    for _ in $(seq 1 "$1"); do
        is_healthy && return 0
        sleep 2
    done
    return 1
}

mm_state() {
    timeout 3 mmcli -m any --output-keyvalue 2>/dev/null | grep '^modem\.generic\.state ' | awk -F': ' '{print $2}'
}

# True if WWAN is soft-blocked via rfkill - i.e. off on purpose (airplane
# mode, manually turned off, whatever). Checked before any recovery action
# so this script never fights an intentional rfkill block.
wwan_radio_blocked() {
    rfkill list wwan 2>/dev/null | grep -q 'Soft blocked: yes'
}

# Waits for ModemManager's own enable attempt to land somewhere other
# than "disabled". Returns failure only if it settles into (and stays)
# disabled - i.e. MM tried and gave up, not just "hasn't gotten there yet".
wait_mm_enabled() {
    for _ in $(seq 1 "$1"); do
        case "$(mm_state)" in
            ""|disabled) : ;;
            *) return 0 ;;
        esac
        sleep 2
    done
    [ "$(mm_state)" = "disabled" ] && return 1 || return 0
}

# wait_mm_enabled alone stopped being sufficient after the 2026-07-25 NM
# upgrade (see header). Try a direct enable before giving up.
ensure_enabled() {
    wait_mm_enabled "$1" && return 0
    log "modem stuck disabled, trying direct enable"
    timeout 10 mmcli -m any -e >/dev/null 2>&1
    wait_mm_enabled 5
}

# Real connectivity test, not just "MM says connected" - see the
# 2026-08-06 header note. Pings straight out the kernel interface (NM
# device name is $NMDEV, kernel iface is wwan0). Retries with a wait
# between attempts since right after enable/reconnect the route isn't up
# yet - installed asynchronously by 99-wwan-fix-route once NM fires its
# "up" dispatcher event - so an immediate single check would false-negative
# on a modem that's actually fine and just hasn't finished that step yet.
# 1.1.1.1 is a well-known, highly-available anycast target - not carrier-
# or DNS-dependent, so a failure here means real data-plane trouble.
data_plane_ok() {
    local tries="${1:-5}"
    local i
    for i in $(seq 1 "$tries"); do
        if ip -4 addr show dev wwan0 2>/dev/null | grep -q 'inet '; then
            ping -I wwan0 -c 2 -W 2 1.1.1.1 >/dev/null 2>&1 && return 0
        fi
        sleep 2
    done
    return 1
}

# Full QMI/MBIM firmware reset - one level past ensure_enabled/
# recover_cycle, which only ever cycle the NM/MM bearer or re-probe the
# PCI device. Neither touches modem firmware state, which is what was
# actually wedged on 2026-08-06 (control plane fine, data plane dead).
# mmcli -m any handles the post-reset re-enumeration (modem index can
# change across a reset).
reset_modem() {
    log "resetting modem firmware (data plane check failed)"
    timeout 30 mmcli -m any --reset >/dev/null 2>&1
    wait_healthy 15 || return 1
    ensure_enabled 15
}

remove_device() {
    [ -e "/sys/bus/pci/devices/$DEV" ] && echo 1 > "/sys/bus/pci/devices/$DEV/remove"
}

rescan() { echo 1 > /sys/bus/pci/rescan; }

# One remove+rescan cycle, then wait for both the sysfs node and MM's
# enable to land. Called (repeatedly, with backoff) by
# recover_cycle_retrying below.
recover_cycle() {
    remove_device
    sleep 2
    rescan
    wait_healthy 15 || return 1
    ensure_enabled 10
}

# 2026-08-06 (2nd finding): a single recover_cycle only clears the error-47
# wedge about half the time in practice (see header note) - it's the right
# mechanism, just not reliable as a one-shot. Retry it with backoff before
# giving up, so an unlucky first attempt doesn't leave the modem dead until
# someone notices and re-runs this by hand.
recover_cycle_retrying() {
    local attempts="${1:-4}"
    local i
    for i in $(seq 1 "$attempts"); do
        log "remove+rescan attempt $i/$attempts"
        if recover_cycle; then
            [ "$i" -gt 1 ] && log "remove+rescan succeeded on attempt $i/$attempts"
            return 0
        fi
        [ "$i" -lt "$attempts" ] && sleep $((i * 3))
    done
    return 1
}

nm_state() {
    timeout 3 nmcli -g GENERAL.STATE device show "$NMDEV" 2>/dev/null | cut -d' ' -f1
}

wait_idle() {
    for _ in $(seq 1 "$1"); do
        case "$(nm_state)" in
            ""|20|30) return 0 ;;  # gone, unavailable, or disconnected
        esac
        sleep 1
    done
    return 1
}

# NM reporting the device idle/disconnected doesn't mean ModemManager's own
# bearer teardown - and the MHI ring underneath it - has actually finished;
# NM's state can flip to disconnected before that completes. Poll MM's own
# state directly too, one layer closer to the transport. This only ever
# *waits*; per the 2026-07-21 lesson above, it must never issue its own
# disconnect - that raced MM's in-flight one and wedged the modem hard
# enough to need a reboot.
mm_bearer_busy() {
    case "$(mm_state)" in
        connected|connecting|disconnecting) return 0 ;;
        *) return 1 ;;
    esac
}

wait_mm_idle() {
    for _ in $(seq 1 "$1"); do
        mm_bearer_busy || return 0
        sleep 1
    done
    return 1
}

# Launches the actual recovery (the 'recover' case below) as its own
# transient systemd unit, genuinely detached from systemd-suspend.service.
# A plain `(...) & disown` is NOT enough here: disown only stops bash
# from sending SIGHUP, it does not remove the child from its cgroup, and
# systemd-suspend.service has KillMode=control-group - the moment that
# service unit stops (right after this post hook returns), systemd kills
# every process still in its cgroup, disowned or not. Confirmed live
# 2026-07-30: the old disowned subshell never got to run ensure_enabled
# at all - a manual `mmcli -e` right after worked instantly, proving MM
# was fine and ready, nothing ever called it.
recover_in_background() {
    systemd-run --quiet --collect --unit="quectel-wwan-recover-$$" \
        /usr/local/sbin/quectel-wwan-fix.sh recover
}

case "$1" in
    pre)
        # Do not issue our own disconnect (see history above) - just give
        # ModemManager's own in-flight teardown a few seconds to land.
        case "$(nm_state)" in
            ""|20|30) : ;;  # already idle, nothing to do
            *)
                if wait_idle 8; then
                    log "pre-suspend: gsm connection settled before suspend (NM)"
                else
                    log "pre-suspend: gsm connection still busy after 8s (NM), suspending anyway"
                fi
                ;;
        esac
        if wait_mm_idle 10; then
            log "pre-suspend: modem bearer confirmed idle (MM)"
        else
            log "pre-suspend: modem bearer still busy ($(mm_state)) after 10s, suspending anyway"
        fi
        # Even MM-confirmed idle doesn't guarantee the MHI ring has fully
        # drained yet - that gap is what let mhi_pci_suspend() see stale
        # in-flight elements at freeze time. /sys/kernel/debug/mhi doesn't
        # exist on this kernel, so there's no way to poll the ring
        # directly; this is a fixed extra safety margin, not a real check.
        sleep 2
        # The actual fix (see 3rd 2026-07-30 note): detach the driver so
        # mhi_pci_suspend() never runs at all. Everything above is just
        # trying to let the modem settle first before we do this.
        log "pre-suspend: unbinding mhi-pci-generic driver"
        unbind_driver
        ;;
    post)
        if wait_pci_config_ready 25; then
            log "post-resume: PCI link back, rebinding mhi-pci-generic driver"
        else
            log "post-resume: PCI config space still not answering after 5s, rebinding anyway"
        fi
        bind_driver
        recover_in_background
        ;;
    recover)
        # Runs as its own transient unit via systemd-run (see
        # recover_in_background) - not invoked directly by systemd-sleep.
        if wwan_radio_blocked; then
            log "WWAN radio soft-blocked (rfkill) - leaving modem off, no recovery needed"
            exit 0
        fi
        if wait_healthy 30 && ensure_enabled 10; then
            log "modem recovered after resume"
        else
            log "modem not enabled after resume, forcing remove+rescan"
            if recover_cycle_retrying; then
                log "modem recovered after remove+rescan"
            else
                log "modem still not enabled after resume + remove+rescan retries exhausted"
                exit 1
            fi
        fi
        # MM reporting connected/registered doesn't mean data actually
        # flows - see 2026-08-06 header note. Verify before declaring
        # victory; escalate to a full firmware reset if it doesn't.
        if data_plane_ok 10; then
            log "data plane verified after resume"
            exit 0
        fi
        if reset_modem && data_plane_ok 10; then
            log "modem recovered after firmware reset"
            exit 0
        fi
        log "modem enabled but data plane still dead after firmware reset"
        exit 1
        ;;
    boot)
        if wwan_radio_blocked; then
            log "WWAN radio soft-blocked (rfkill) - leaving modem off, no recovery needed"
            exit 0
        fi
        if wait_healthy 15 && ensure_enabled 10; then
            log "modem healthy at boot"
        else
            log "modem not enabled after 30s wait, forcing PCI remove+rescan"
            if recover_cycle_retrying; then
                log "modem recovered after PCI rescan"
            else
                log "modem still not enabled after PCI rescan retries exhausted"
                exit 1
            fi
        fi
        if data_plane_ok 10; then
            log "data plane verified at boot, no action needed"
            exit 0
        fi
        if reset_modem && data_plane_ok 10; then
            log "modem recovered after firmware reset"
            exit 0
        fi
        log "modem enabled but data plane still dead after firmware reset"
        exit 1
        ;;
esac
