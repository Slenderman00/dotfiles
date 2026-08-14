# Quectel EM160R-GL on the X1 Carbon Gen 12

Everything here exists because of one modem. The authoritative account is the
comment header of `manual/usr/local/sbin/quectel-wwan-fix.sh`, which is a dated
log of what was tried and what it broke — read that before changing anything.
Short version:

## The pieces

| File | Job |
|---|---|
| `usr/local/sbin/quectel-wwan-fix.sh` | Recovery state machine. Invoked as `boot` by the service, and as `pre`/`post` by systemd around suspend via the symlink in `/usr/lib/systemd/system-sleep/`. |
| `etc/systemd/system/wwan-modem-fix.service` | Runs the script with `boot` at startup. Boot only — the unhealthy branch does a live PCI remove, which must never run mid-suspend. |
| `etc/NetworkManager/dispatcher.d/99-wwan-fix-route` | The address arrives with `noprefixroute`, so the /30 subnet route and the default route (metric 700) have to be added by hand when `wwan0mbim0` comes up. |
| `etc/udev/rules.d/99-disable-em160-rp-wakeup.rules` | PCI root port `00:1c.6` was waking the machine every ~90s via ACPI PME. Wakeup is disabled on the root port rather than pinning the modem in D0 — the D0 approach broke suspend and hurt WiFi throughput via RF coex. |
| `waybar/.config/waybar/wwan-status.sh` | Status readout in the bar. |
| ModemManager fork | See the README. The QMI slot-EID patch is load-bearing. |

## Failure modes already diagnosed — do not re-litigate

1. **Pre-suspend PCI remove corrupts the firmware.** Yanking the PCI device
   before suspend, even after `mmcli --disable`, wedges the modem into
   `QMI protocol error (47): UnknownError` until a hard power cycle. The script
   never touches the PCI device pre-suspend.
2. **A second disconnect races ModemManager's own.** ModemManager drops its
   sleep inhibitor as soon as it *attempts* a disconnect, without confirming it
   completed, leaving the MHI channel mid-transaction so `mhi_pci_suspend()`
   returns `-EBUSY` and the suspend transition aborts — 684 suspend/resume
   cycles in 21 hours on 2026-07-19/20. Adding `nmcli device disconnect` to the
   `pre` hook made it worse: it raced MM's in-flight teardown and wedged the
   modem hard enough to need a reboot. `pre` only *waits*; it never issues its
   own disconnect.
3. **`wwan0` existing does not mean the modem is ready.** The sysfs node appears
   as soon as the MHI channels come up, before the firmware answers QMI, so
   ModemManager enables too early, gets error 47, and never retries — leaving a
   modem that looks healthy but is dead. Healthiness therefore also requires MM
   to get past `disabled` within a grace window, else escalate to remove+rescan.
