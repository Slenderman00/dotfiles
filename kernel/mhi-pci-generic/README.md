# mhi_pci_generic for the EM160R-GL

A patched build of the kernel's MHI PCI driver, installed through DKMS. It
replaces the sleep hook half of `quectel-wwan-fix.sh`. The driver now handles
suspend and resume itself, so userspace never unbinds it.

| Patch | Replaces | Fixes |
|---|---|---|
| `0001` | – | Upstream bug: a failed system suspend left runtime PM disabled, and the health check off, for good |
| `0002` | – | Upstream bug: a timer use-after-free when the driver is removed while a recovery is finishing |
| `0003` | the `pre` hook stopping the recovery unit (I8) | The recovery worker is not freezable, so it could keep running into a suspend: holding the device lock through a reset, or loading firmware after storage has suspended. It now stops at `prepare` and picks up again at `complete`. A pending recovery also holds a runtime PM reference, so autosuspend can no longer silently drop it |
| `0004` | the `pre`/`post` unbind + rebind (I3) | Powers MHI fully down on system suspend and brings it back up on resume, all inside the driver. The `-EBUSY` that aborted suspend is `pending_pkts`: an uplink transfer the modem never completed (the device uses sideband wake, so `dev_wake` is never the cause) |
| `0005` | `bind_modem()`'s settle-and-retry (I4, I12) | Waits for the MHI register BAR to read back the same sane value for 2 s straight before powering up. Config space answering is not enough: in the cold-link fault the BAR answers at first, then drops out partway through power-up. Also restores config space again when a reset wiped it (ACPI `_RST` does not wait for the device) |
| `0006` | `recover_link()`'s repeated cycles (I11) | Recovery retries up to 4 times with a device reset in between. Upstream tries one reset and then gives up silently. Coming back in EDL no longer counts as recovered |

One deliberate difference from the unbind workaround: an unbound device sleeps
in D0, while the bound driver lets the PCI core put it in D3hot. This modem
already spends most of its runtime-suspended time in D3hot, but check it anyway
(below).

The patches are `git format-patch` output against the upstream tree, so
`git am` applies them to a kernel checkout too.

Not covered, and still userspace's job: the dead-PDN wedge (I5, `mmcli
--reset`), and everything about NetworkManager/ModemManager policy (I6, I7).

## Install

```bash
sudo pacman -S --needed dkms linux-zen-headers
make clean
sudo cp -rT . /usr/src/mhi-pci-generic-em160r-7.1.9.1
sudo dkms install mhi-pci-generic-em160r/7.1.9.1
```

Then take the old workaround out of the way. If the sleep hook stays, it keeps
unbinding the driver, and the patches never run:

```bash
sudo rm /usr/lib/systemd/system-sleep/quectel-wwan-suspend.sh
sudo systemctl disable wwan-modem-fix.service
sudo modprobe -r mhi_pci_generic && sudo modprobe mhi_pci_generic
```

Check that the patched module is the one loaded:

```bash
modinfo -n mhi_pci_generic               # .../updates/dkms/mhi_pci_generic.ko.zst
cat /sys/module/mhi_pci_generic/srcversion
```

`srcversion` is a checksum of the driver source. Stock is
`875261CCFF7934C97F778D1`; this series is `48E85A0C983833E11C0EB54`.

The module is not in the initramfs, so the UKIs do not need rebuilding.

## What a good resume looks like

```
mhi-pci-generic 0000:08:00.0: powering MHI back up after system sleep
mhi-pci-generic 0000:08:00.0: device recovery started (attempt 1/4)
mhi mhi0: Wait for device to enter SBL or Mission mode
mhi-pci-generic 0000:08:00.0: Recovery completed (attempt 1)
```

Watch with `journalctl -k -f | grep -E 'mhi|0000:08:00'`. Worth checking:

- **Sleep power state.** For the first few cycles, turn on the PCI core's debug
  message and check which state the modem went into:

  ```bash
  echo 'file drivers/pci/pci-driver.c +p' | sudo tee /sys/kernel/debug/dynamic_debug/control
  # suspend + resume, then:
  journalctl -k -b | grep '0000:08:00.0: PCI PM: Suspend power state'
  ```

- **Plain suspend/resume.** Expect the lines above, and no `PM: suspend entry`/
  `exit` storms.
- **`config space lost, restoring it`.** Appears when a reset wiped the modem's
  config space. Fine if the recovery still completes; worth a note either way.
- **Radio off across a suspend.** `nmcli radio wwan off`, suspend, resume, then
  `nmcli radio wwan on`. The modem should connect. Under the old hook this left
  the driver unbound (docs/wwan.md item 16).
- **Lid closed right after opening.** A running recovery stops at its next step
  when a suspend begins, but the step in progress has to finish first. On a
  normal resume that step is the modem's boot, so expect suspend to wait up to
  about 20 s. If a device reset happens to be in progress and falls back to a
  bus reset, the wait can reach about a minute.
- **Tally over a few days:**
  `journalctl -k | grep -oE 'Recovery (completed( after reset)? \(attempt [0-9]+\)|failed after [0-9]+ attempts)' | sort | uniq -c`

## Roll back

```bash
sudo dkms remove mhi-pci-generic-em160r/7.1.9.1 --all
sudo ../../manual/install.sh -y          # restores the sleep hook and service
sudo modprobe -r mhi_pci_generic && sudo modprobe mhi_pci_generic
```

## When a kernel update breaks the build

That is deliberate. The Makefile compares the new kernel's stock module
`srcversion` against the baseline, and refuses to build if they differ. Patches
that still apply to a changed file can quietly undo an upstream fix. Until the
series is rebased, the stock module loads on that kernel, and suspend is back to
the old behaviour.

To rebase:

1. Replace `upstream/pci_generic.c` with the new kernel's copy, from
   `git.kernel.org/.../stable/linux.git/plain/drivers/bus/mhi/host/pci_generic.c?h=v<version>`.
2. Build it unpatched, and check that `modinfo -F srcversion` matches the stock
   module. If it does not, the distro kernel carries its own changes.
3. Put that in `BASELINE_SRCVERSION`, then `git am` the series onto the new file
   in a scratch repo, fix up, and re-export into `patches/`.
4. Bump `PACKAGE_VERSION` and `BUILD_EXCLUSIVE_KERNEL` in `dkms.conf`.
