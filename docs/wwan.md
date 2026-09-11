# Quectel EM160R-GL on the X1 Carbon Gen 12

Everything here exists because of one modem. The invariants — the things that
must not be re-litigated — are the `I1`..`I13` list at the top of
`manual/usr/local/sbin/quectel-wwan-fix.sh`. Read that before changing
anything. The narrative version of how each one was learned is archived at the
bottom of this file.

Quick triage when mobile broadband is not working:

```
quectel-wwan-fix.sh check
journalctl -t quectel-wwan-fix -n 50
```

`check` answers the question that cost three weeks of thrashing: *is the radio
actually supposed to be on right now?*

It also distinguishes the two states the old output conflated, which is the
distinction that matters most in a hurry:

- `PCI driver: UNBOUND` with `bus 08: populated` — the device is there, the
  driver is not. Cheap to fix, `boot` will do it.
- `bus 08: EMPTY` — the device is *off the bus*. Nothing at runtime gets it
  back (item 12); if the port is not shown as held awake, this is cold-power-
  cycle territory.

## The pieces

| File | Job |
|---|---|
| `usr/local/sbin/quectel-wwan-fix.sh` | Recovery state machine. Invoked as `boot` by the service, `pre`/`post` by systemd around suspend via the symlink in `/usr/lib/systemd/system-sleep/`, `recover` by its own transient unit, and `check` by a human. |
| `etc/systemd/system/wwan-modem-fix.service` | Runs the script with `boot` at startup, after NM and MM. Boot only — the escalation path resets the PCIe link, which must never run mid-suspend. |
| `etc/NetworkManager/dispatcher.d/99-wwan-fix-route` | The address arrives with `noprefixroute`, so the on-link subnet route and the default route (metric 700) are asserted by hand when `wwan0mbim0` comes up. |
| `etc/systemd/network/20-wwan.network` | Tells systemd-networkd to keep its hands off `wwan0`. NM owns it. |
| `etc/udev/rules.d/99-disable-em160-rp-wakeup.rules` | PCI root port `00:1c.6` was waking the machine every ~90s via ACPI PME. Wakeup is disabled on the root port rather than pinning the modem in D0 — the D0 approach broke suspend and hurt WiFi throughput via RF coex. |
| `waybar/.config/waybar/wwan-status.sh` | Status readout in the bar. |
| ModemManager fork | See the README. The QMI slot-EID patch is load-bearing. |
| `kernel/mhi-pci-generic/` | Patched MHI PCI driver (DKMS). Handles suspend, resume and recovery in the kernel. Once it is installed, the sleep hook symlink must go (item 16). |

## Failure modes already diagnosed — do not re-litigate

1. **Pre-suspend PCI remove corrupts the firmware.** Yanking the PCI device
   before suspend, even after `mmcli --disable`, wedges the modem into
   `QMI protocol error (47): UnknownError` until a hard power cycle. The script
   never touches the PCI device pre-suspend. (I1)
2. **A second disconnect races ModemManager's own.** ModemManager drops its
   sleep inhibitor as soon as it *attempts* a disconnect, without confirming it
   completed, leaving the MHI channel mid-transaction so `mhi_pci_suspend()`
   returns `-EBUSY` and the suspend transition aborts — 684 suspend/resume
   cycles in 21 hours on 2026-07-19/20. Adding `nmcli device disconnect` to the
   `pre` hook made it worse: it raced MM's in-flight teardown and wedged the
   modem hard enough to need a reboot. `pre` only *waits*; it never issues its
   own disconnect. (I2)
3. **`wwan0` existing does not mean the modem is ready.** The sysfs node appears
   as soon as the MHI channels come up, before the firmware answers QMI. And a
   modem MM reports as `connected` can still have a completely dead PDN session
   (100% loss to its own gateway). Only a real packet test proves it works, and
   only `mmcli --reset` clears that particular wedge. (I5)
4. **Waiting on MM/NM state does not fix the suspend `-EBUSY`.** It fails
   identically with the modem fully disabled, so the busy condition is below
   MM's visibility. Unbinding the driver pre-suspend — so the kernel never calls
   `mhi_pci_suspend()` — is what fixed it. That is *not* the same as I1: the
   device stays on the bus, nothing re-enumerates. (I3)
5. **Rebinding too early drops the modem into the bootloader.** The probe's
   first MMIO read on a link that has not retrained reads `0xffffffff`, fails
   MMIO setup (`CHDB offset: 0xffffffff is out of range` → `Error configuring
   MMIO registers` → `MHI did not enter READY state`), and the modem falls back
   to PBL.

   **Polling config space is not the gate.** That was the 2026-07-31 fix and it
   never worked: config space answers over the link long before the endpoint's
   BARs are live, so `wait_pci_config_ready` returned in well under a second and
   the probe still landed cold. Every post-resume rebind between 2026-07-31 and
   2026-08-19 hit the fault — which is why the recovery ladder ran on *every
   single resume* for three weeks and was mistaken for a flaky modem. The gate
   is a settle delay plus verification: bind, watch the kernel log for the MMIO
   fault, and on failure unbind and rebind with a doubled settle (I12). (I4)
6. **NetworkManager's WWAN switch is not the kernel's rfkill switch.**
   `nmcli radio wwan off` persists in `/var/lib/NetworkManager/NetworkManager.state`
   and survives reboots, while kernel rfkill reads *unblocked*. From 2026-08-10
   16:05 (`audit: op="radio-control" arg="wwan-enabled:off" uid=1000`) until
   2026-08-18 the script therefore thought the radio was on, enabled the modem
   itself, and NM immediately put it back to low power — so its data-plane check
   could never pass and **every single resume escalated into remove+rescan
   storms and firmware resets against a radio that was off on purpose**. Nothing
   was wrong with the hardware: `nmcli radio wwan on` reached
   connected + verified data in under 20 seconds, first try, zero recovery
   actions. Check NM's switch before doing anything. (I7)
7. **The script cannot connect the modem; only NM can.** The old version's
   success criterion was a working data plane, but nothing in it ever asked NM
   to activate the connection — an unreachable goal that it then "fixed" by
   escalating destructively. The goal state is `nmcli device show wwan0mbim0`
   reporting `100 (connected)`. (I6)
8. **Two recoveries at once.** The transient unit was named with `$$`, so a
   recovery that outlived its resume kept doing remove+rescan while the next
   resume's recovery ran against the same device (2026-08-14 13:41 → 14:07).
   Fixed unit name, and `pre` stops it. (I8)
9. **Rate-limit escalation across events, not the steps within one recovery.**
   The original form of this — "retrying a destructive fix is not a fix" — was
   over-generalised from the 2026-08-10..18 storms, and those were pointless
   because the radio was off on purpose (item 6), not because a repeated reset
   never works. Read as the latter it did real damage: the 2026-08-18 rewrite
   cut recovery to a single destructive cycle, and this hardware has never once
   recovered in one (item 13). One `do_recovery()` per 15 minutes; the cycles
   inside it are bounded by their own try counts. (I9)
10. **systemd-networkd was managing `wwan0` in parallel with NM.**
    `20-wwan.network` matched `Type=wwan` and configured the same link NM owns.
    Directly evidenced, not inferred:
    - networkd logged `Foreign process 'NetworkManager[1070]' changed sysctl
      '/proc/sys/net/ipv6/conf/wwan0/disable_ipv6' from '0' to '1', conflicting
      with our setting to '0'`
    - `RequiredForOnline=routable` made `systemd-networkd-wait-online.service`
      block for 2 minutes and then fail on every boot — the top entry in
      `systemd-analyze blame`, ahead of `wwan-modem-fix.service` itself
    - networkd was publishing the carrier's DNS servers for a link it does not
      own (`/run/systemd/netif/links/46`, `ADMIN_STATE=configuring`)

    The link is now `Unmanaged=yes`. `20-wlan.network` and `20-ethernet.network`
    have the same shape and the same conflict with NM; they were left alone.

11. **systemd-networkd's default route over the modem had metric 0.** Alongside
    the intended `default via <gw> dev wwan0 proto static metric 700`, the
    kernel carried a second `default via <gw> dev wwan0 proto unspec` with no
    metric — i.e. metric 0, which beats wlan0's 600, so `ip route get 1.1.1.1`
    went out the modem and all traffic ran over metered mobile data while on
    Wi-Fi. It also showed up in NM's applied config (`IP4.ROUTE[3]: dst =
    0.0.0.0/0, mt = 0`), which made it look like NM's own device route.

    It was networkd's. Confirmed by the `Unmanaged=yes` change in item 10:
    with networkd off the link, the metric-0 route is gone, NM shows only its
    two metric-700 routes, and the default path is back on wlan0. No
    `ipv4.route-metric` change on the `Telia 4G` connection is needed. Note
    that `RouteMetric=700` was set in the old `20-wwan.network` and did not
    apply to this route — it only covers `[DHCPv4]` and `[IPv6AcceptRA]`.

12. **Never `echo 1 > /sys/bus/pci/devices/0000:08:00.0/remove`.** It is a
    one-way door on this machine. Root port `00:1c.6` has **no hotplug
    controller** (no entry under `/sys/bus/pci/slots/` maps to it) and
    `reset_method: pm`. The moment bus 08 is empty the port drops to `D3cold`,
    the link is down, and `echo 1 > /sys/bus/pci/rescan` can never reach the
    device again.

    Confirmed the hard way on 2026-08-19. After one script-initiated
    remove+rescan left the modem off the bus, none of the following produced a
    *single* kernel log line:

    - `echo 1 > /sys/bus/pci/rescan` (repeatedly)
    - `echo on > .../0000:00:1c.6/power/control` — port stayed `D3cold`
    - `rfkill block wwan` / `unblock wwan` — the ACPI switch works, but there
      was no device on the bus for it to re-enumerate into

    Removing and rescanning the **root port itself** did work (bus 0 is always
    enumerable), and brought the port back in `D0` with `pcieport` rebound —
    but bus 08 still came up empty (`disabling bridge window … to [bus 08]
    (unused)`), and a subsequent `reset_subordinate` + rfkill cycle did not
    bring the modem back either. The modem was gone until a cold power cycle.

    So: recovery goes through the **parent port**, never the endpoint. A
    secondary bus reset (`reset_subordinate`) drives PERST# at the M.2 device —
    the strongest reset available at runtime — and unlike a remove it cannot
    strand anything, because the port stays enumerated from bus 0 regardless of
    what the endpoint does. (I10)

13. **One reset cycle is never enough, and re-enumeration cannot fix a
    bootloader.** Across the entire journal:

    | | attempts | successes |
    |---|---|---|
    | first cycle | 20 | **0** |
    | second cycle | 17 | **17** |

    The first cycle re-enumerates the device under its EDL identity
    (`17cb:0304`, `qcom-sdx24`, which then fails to load
    `qcom/prog_firehose_sdx24.mbn`) — that is what clears the wedge. The second
    brings it back as `1eac:100d` with the wwan ports attached. The 2026-08-18
    rewrite replaced a 4-attempt loop with a single attempt, so it stopped
    exactly one cycle short on every resume, every time.

    A modem *already* in PBL — `No firmware image defined or !sbl_size ||
    !seg_len`, which appears in the journal exactly three times, once for each
    resume under that rewrite — is a firmware-load state, not an enumeration
    one. Reset it while it is on the bus; never remove it (item 12). (I11)

14. **Unbind/rebind is free — use it before anything else.** It does not
    re-enumerate and cannot strand the device, and it is the correct response
    to the item 5 MMIO fault. The old code treated a failed probe as grounds
    for destructive escalation, which is how a two-second retry turned into a
    PCI remove. (I12)

15. **The `D0` pin on the root port is scoped to a running recovery and must
    never survive into a suspend.** Pinning `00:1c.6` in `D0` permanently broke
    suspend and tanked WiFi throughput via RF coex — that is why
    `99-disable-em160-rp-wakeup.rules` disables PME wakeup instead of forcing
    `D0`. But the pin is also the only thing keeping an empty bus 08 reachable
    (item 12), so a *failed* recovery deliberately leaves it held rather than
    stranding the device; the `pre` hook releases it before every suspend. (I13)

16. **The unbind workaround can leave the modem without a driver, and that
    looks exactly like a wedge.** On 2026-09-02 `post` was changed, on the
    machine only and never in this repo, to exit straight away when WWAN is off
    on purpose. The aim was to avoid blocking the resume while `user.slice` is
    frozen. But `pre` had already unbound the driver, and nothing rebinds it
    when the radio is turned back on. The modem sits on the bus as `1eac:100d`
    in `D0`, perfectly healthy, with no driver, no `wwan0`, and nothing for
    ModemManager to find.

    Seen twice in a row. On 2026-09-10 the radio went on at 10:22:17 and the
    machine was rebooted 21 s later. On 2026-09-11 the radio went on at 07:21:46
    and `check` then showed `PCI driver: UNBOUND`. `echo 0000:08:00.0 >
    /sys/bus/pci/drivers/mhi-pci-generic/bind` is the whole fix. This is the
    structural weakness of doing suspend handling from userspace: every early
    exit in the hook is a path that can strand the driver. It is why suspend
    handling has moved into the driver (below).

## Moving suspend handling into the driver

`kernel/mhi-pci-generic/` is a patched `mhi_pci_generic`, installed with DKMS.
Its README has the details. It replaces the parts of this script that were only
ever working around the driver:

- **I3.** The suspend `-EBUSY` is not a mystery below ModemManager. The EM1xx
  config uses sideband wake, so `dev_wake` never moves, and the only other
  source in `mhi_pm_suspend()` is `pending_pkts`: an uplink transfer the modem
  never completed. The driver now powers MHI down for system sleep, which is
  exactly what the unbind did, and powers it back up on resume, without ever
  unbinding.
- **I4 / I12.** The cold-link fault is not a BAR that was never live. Before
  `CHDBOFF` is read, power-up has already read `BHIOFF` (with a range check),
  `EXECENV` and `MHISTATE`, and polled for `MHICTRL` RESET to clear. All of
  those need real values to pass. So the BAR answers at first, and then stops
  answering partway through power-up. From that point every read is all-ones:
  the READY poll passes on a bogus `MHISTATUS`, and `CHDBOFF` fails the range
  check. The likely cause is the link bouncing while the modem boots, but that
  is inferred, not measured. It fits the evidence that a ≥2 s settle before
  binding made the fault stop. The driver now waits for `CHDBOFF` to read back
  the same sane value for a continuous window before it powers up. Recovery
  restores config space and retries if the fault gets through anyway.
- **I11.** Recovery retries with a device reset between attempts, where
  upstream made one attempt and gave up silently.

What stays in userspace is what was always policy: NM's switch (I6, I7), the
dead-PDN `mmcli --reset` (I5), and the routes. The earlier argument against a
kernel module was that it would fight NM from a place where NM's intent is
invisible. That still holds, and it is why the patches only bring the device
back to the state boot leaves it in, and never touch the radio.

---

## Archive: the original script header, verbatim

Kept because it is the primary source for the dates and log evidence behind the
invariants. Superseded as *instructions* by the `I1`..`I13` list in the script.

```
!/bin/sh
Recover the Quectel EM160R-GL (mhi_pci_generic, PCI 0000:08:00.0) after
suspend/resume and cold boot.

History: this used to gracefully disconnect via ModemManager and force a
full PCI remove before suspend, then rescan after. In practice, yanking
the PCI device pre-suspend (even after mmcli --disable) corrupts the
modem firmware into a state where QMI refuses to re-enable
("QMI protocol error (47): UnknownError") until a hard power cycle -
worse than the problem it was solving. So this script never touches the
PCI device pre-suspend.

2026-07-21: root cause of the actual "keeps waking/won't sleep" loop
found. It's not a wake-source issue (disabling wakeup on the root port
in 99-disable-em160-rp-wakeup.rules doesn't touch this). At the moment
suspend is requested, NetworkManager's GSM connection is often still
mid-activation ("prepare"/"deactivating"). ModemManager's own sleep
monitor drops its inhibitor as soon as it *attempts* a disconnect,
without confirming it actually completed (seen in logs: "failed to
disconnect modem: ... Object does not exist" immediately followed by
"ready to sleep; dropping inhibitor"). That leaves the MHI channel
mid-transaction when the kernel freezes tasks, so mhi_pci_suspend()
returns -EBUSY, the whole suspend transition aborts, and the box never
actually sleeps - it just spins entry/exit every ~30s (684 times over
21h on 2026-07-19/20).

First attempt at a fix had pre) call `nmcli device disconnect` itself.
That was wrong: ModemManager is *already* issuing its own disconnect at
the same moment, and firing a second independent disconnect at the same
MBIM channel raced it, which kept the modem from reaching M3 cleanly and
wedged it hard enough on the next resume that even remove+rescan
couldn't bring it back (needed a reboot). Do NOT call nmcli/mmcli
disconnect from here again. pre) only *waits* for MM's own in-flight
teardown to land, without adding a second one.

Invoked two ways:
 - As a systemd-sleep hook (symlinked into
   /usr/lib/systemd/system-sleep/), called automatically with
   $1=pre|post around suspend/hibernate.
 - As wwan-modem-fix.service's ExecStart at boot, called with $1=boot.
   (Boot-only: do NOT wire this into suspend/hibernate/hybrid-sleep
   target.wants - the unhealthy branch below does a live PCI remove,
   which must never run mid-suspend.)

2026-07-21 (2nd finding, same day): is_healthy only checks that the
wwan0 sysfs node exists, which happens as soon as the MHI channels come
up - before the Quectel firmware is actually ready to answer QMI. After
a remove+rescan, ModemManager races in immediately, tries to enable the
modem too early, and gets "QMI protocol error (47): UnknownError" on
the operating-mode-set. MM does not retry on its own, so the modem is
left sitting in state=disabled/power-state=off indefinitely - "healthy"
sysfs-wise but dead to ModemManager/NetworkManager. mmcli -e and
mmcli --reset both fail with the same error 47 once it's wedged like
this; only a fresh remove+rescan clears it. So healthiness now also
requires MM to get the modem past "disabled" within a grace window;
if it doesn't, escalate to remove+rescan same as the sysfs-not-healthy
case.

2026-07-30: since the 2026-07-25 upgrade (kernel 7.1.4 + NetworkManager
1.56.1 -> 1.58.0), wait_mm_enabled has been timing out on nearly every
boot/resume, tripping the "still not enabled" escalation to remove+rescan
constantly - which itself often then fails too (see boot log 07-26
onward). Turns out the modem was never actually wedged: `mmcli -m any -e`
brings it straight to registered/home/attached every time, instantly.
What changed is that NetworkManager stopped proactively calling that
enable itself once MM reports 'disabled' - nothing NM-side ever nudges
it anymore, so wait_mm_enabled just sits there watching nothing happen.
(NM still won't pick up the resulting connection afterwards either - that
half needs a NetworkManager restart, which looks like an NM-side bug
outside what this script can fix - but getting MM itself out of
'disabled' is real progress and is cheap/safe to try before reaching for
remove+rescan.)
ensure_enabled() below tries a direct `mmcli -e` first; only if that
genuinely fails do callers fall through to the disruptive remove+rescan
path.

Important: 'disabled' also means exactly what it says when you've
rfkill-blocked WWAN yourself (airplane mode, power saving, whatever).
wwan_radio_blocked() checks that first and, if soft-blocked, skips
recovery entirely - this script must never force the modem back on
against an intentional rfkill block, and must never remove+rescan a
device you deliberately turned off.

2026-07-30 (2nd change, same day): the pre) wait was still letting
mhi_pci_suspend() see an in-flight MHI transaction and return -EBUSY,
aborting suspend entirely - confirmed live (08:20 suspend attempt,
same failure signature as the original 07-19/07-20 bug, and the
NetworkManager 1.58.0 upgrade probably makes MM's own teardown timing
less predictable than when this was first tuned). NM's nm_state going
idle/disconnected is not proof the modem's own bearer teardown - and the
MHI ring under it - has actually finished; it can flip before that's
true. wait_mm_idle polls ModemManager's own state directly as a second,
closer-to-the-transport check. Still *only* waits/polls - see the
2026-07-21 lesson above on why this must never fire its own disconnect.

2026-07-30 (3rd change, same day): wait_mm_idle didn't help either -
confirmed live that mhi_pci_suspend() still returns -EBUSY even with the
modem fully `mmcli -d` disabled (state=disabled) before suspend, failing
in under a second, same as always. So the busy condition has nothing to
do with ModemManager/NetworkManager state at all - waiting on either was
always solving the wrong layer. It's something below MM's visibility
(likely periodic radio/signal-quality polling or GNSS traffic keeping
the MHI channel active) that only the kernel side can see.
No module parameter exists to disable mhi_pci_generic's suspend hook
(checked `modinfo mhi_pci_generic` - no parm: entries), and PCI wakeup
is already disabled on this device (power/wakeup: disabled), so it's
not a wake-source race either.
The only thing that actually worked, tested live: unbinding the
mhi-pci-generic driver from the PCI device before suspend, so the
kernel never calls mhi_pci_suspend() at all, then rebinding after
resume (which re-probes the device fresh, same codepath as boot/
remove+rescan, so ensure_enabled's existing recovery handles it).
This is NOT the same as the PCI *remove* the 2026-07-19 header history
warns off - remove tears the device off the bus and forces full
re-enumeration, which is what corrupted the firmware before; unbind
only detaches the driver while the device stays present on the bus, no
re-enumeration. But it's only been verified once, with the modem idle/
disabled beforehand - not under an active data session - so the
existing wait_idle/wait_mm_idle settle sequence stays in front of the
unbind as extra insurance, not removed.

2026-07-31: the unbind/rebind trick fixed the suspend-time -EBUSY, but
introduced a new post-resume failure: bind_driver() in post) fired
immediately, before the PCIe link had actually retrained after resume.
The probe's first MMIO read landed on a link that wasn't there yet -
"CHDB offset: 0xffffffff is out of range" / "Error configuring MMIO
registers" / "MHI did not enter READY state" - which cascades into the
modem dropping to EDL/bootloader (qcom-sdx24 identity, tries to push
prog_firehose_sdx24.mbn) and needing a full remove+rescan to recover.
wait_pci_config_ready() polls the device's own config space (present
even while unbound, independent of the driver) until it answers with a
real vendor:device ID instead of all-ones, so bind_driver() only runs
once the link is actually back.

2026-08-06: found a failure mode none of the above catches. A resume at
08:33 hit the remove+rescan escalation and it genuinely failed ("modem
still not enabled after resume + remove+rescan retry", script exited 1,
gave up). A later full reboot then brought the modem's control plane
back looking perfectly healthy - registered home, strong signal (-59
dBm RSSI), MM state connected - and both is_healthy and ensure_enabled
agreed. But zero data actually passed: 100% ping loss even to the
modem's own point-to-point gateway, TCP connects timed out. A plain
bearer cycle (nmcli down/up, same mechanism ensure_enabled/recover_cycle
use) got a fresh IP and still didn't fix it. Only `mmcli --reset` - a
full QMI/MBIM firmware reset, not just an NM/MM reconnect - cleared it;
the modem re-enumerated under a new ModemManager index (modem0 ->
modem1) and passed real traffic within seconds.
Root cause: is_healthy/ensure_enabled only ever checked that MM's state
left "disabled" - they have no way to see that the QMI/MBIM control
plane can report registered/connected while the underlying PDN data
session is still dead. data_plane_ok() closes that gap with a real
packet test; reset_modem() is the escalation once ensure_enabled or
recover_cycle report success but data_plane_ok still fails. Since
ModemManager re-enumerates the modem index on reset, everything here
already goes through `mmcli -m any`, so no index caching to worry about.

2026-08-06 (2nd finding, same day): journal history (Aug 2-6) shows the
error-47 wedge from the 2026-07-21 note above is *common* - roughly half
of all resumes trip the "not enabled" escalation - and recover_cycle's
single remove+rescan attempt only actually clears it on about half of
those (8 of the last 13 escalations in the logs just gave up with "still
not enabled after resume + remove+rescan retry" and exited 1, leaving
the modem dead until the next lucky suspend/resume cycle or a manual
fix). There's nothing wrong with remove+rescan as the mechanism - the
2026-07-21 note already established it's the only thing that clears
error 47 - it just isn't reliable enough as a single shot, probably
because the freshly-rescanned firmware doesn't always finish its own
boot/attach in time for the first ensure_enabled attempt right after.
recover_cycle_retrying() below retries the whole remove+rescan+enable
cycle with backoff instead of giving up after one attempt, so the modem
doesn't need a human to notice and re-run this by hand.
```
