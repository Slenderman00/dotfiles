# dotfiles — ThinkPad X1 Carbon Gen 12 (21KC0053MX)

Branch `x1carbon-gen12`: what it takes to get this machine — Arch, Hyprland,
systemd-boot with unified kernel images, Quectel EM160R-GL WWAN — working from
a fresh install. Portable configs live on `main`.

Start with **[setup/fresh-install.md](setup/fresh-install.md)**; it is the
install order, and it covers the steps that are not files.

## Layout

| Directory | What it is | How it gets applied |
|---|---|---|
| `hypr/ kitty/ nvim/ waybar/ bin/ shell/` | stow packages, target `$HOME` | `./stow.sh` — symlinked, so the repo files are the live files |
| `manual/` | Root-owned drop-ins, at their absolute paths | `sudo manual/install.sh -y` (dry run without `-y`) |
| `setup/` | The bootstrap steps that are commands, not files | read it |
| `templates/` | Files whose contents differ per machine or network | copy, fill in `%%PLACEHOLDERS%%` |
| `modemmanager/` | Patches against the local ModemManager fork | apply before building — see below |
| `kernel/` | Out-of-tree kernel module patches | DKMS — see `kernel/mhi-pci-generic/README.md` |
| `packages/` | `pacman -Qqe` / `-Qqm` manifests | `pacman -S --needed - < packages/pkglist-explicit.txt` |
| `docs/` | Why the hardware workarounds exist | read before changing them |

This is not a mirror of `/etc`. Stock configuration files are not checked in;
where a setting was needed it is a drop-in under `*.d/` instead, so the
packaged files stay untouched and `.pacnew` handling stays boring.

`stow *` does not work here — it would try to stow `manual/` into `$HOME`. Use
`./stow.sh`, which stows only the real packages.

## ModemManager: read before you rebuild

This machine does **not** have the `modemmanager` package. `/usr/bin/ModemManager`
1.25.95 and its plugins are a local `make install` from the fork at
`github.com/Slenderman00/ModemManager`, carrying three patches that are not
upstream and not in the fork's pushed history
(`modemmanager/patches/0001-local-uncommitted-changes.patch`):

- **`mm-shared-qmi.c`** — the EM160R-GL returns a Slot EID TLV that leaves bytes
  unread, so the EID count never matches the physical slot count. Upstream
  treats that as a hard failure and the whole QMI path dies. The patch warns and
  drops the EID data instead. Without it the modem does not work at all.
- **`mm-modem-helpers-qmi.c`**, **`mm-port-qmi.c`** — fallback defines for
  `QMI_WDS_PDP_TYPE_NON_IP` and `QMI_DATA_ENDPOINT_TYPE_ETHERNET`, which landed
  in libqmi after the 1.38.0 release that Arch ships. Build-time only.

Installing the distro package will overwrite all of it and break the modem.

## Hardware workarounds

| Where | What it fixes |
|---|---|
| `kernel/mhi-pci-generic/` | Patched MHI PCI driver: the modem survives suspend, and recovers, without userspace unbinding it. [docs/wwan.md](docs/wwan.md) |
| `manual/usr/local/sbin/quectel-wwan-fix.sh` + `wwan-modem-fix.service` | Recovers the modem after cold boot and around suspend. The suspend half is superseded by the kernel module above. [docs/wwan.md](docs/wwan.md) |
| `99-wwan-fix-route` dispatcher script | The WWAN address arrives with `noprefixroute`; the subnet and default routes have to be added by hand |
| `99-disable-em160-rp-wakeup.rules` | PCI root port behind the modem woke the machine every ~90 s |
| `99-disable-snsl0028-wakeup.rules` | Sensor hub wakeup |
| `disable-uas.conf` | UAS quirk for a Realtek 0bda:9210 enclosure |
| `05-uki-rollback.hook` + `uki-rollback` | Keeps the previous LTS unified kernel image bootable, so a bad update is a menu entry away from recovery instead of a USB stick |
