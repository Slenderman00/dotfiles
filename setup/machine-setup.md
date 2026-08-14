# Stationary lab machine — setup notes

The steps that are not files. Run after `./stow.sh` and `sudo manual/install.sh -y`.

## Packages

```bash
pacman -S --needed - < packages/pkglist-explicit.txt
# AUR packages (yay): packages/pkglist-aur.txt
```

## NVIDIA

- `manual/etc/modprobe.d/` blacklists nouveau and sets `nvidia-drm modeset=1`.
- Hyprland env vars for NVIDIA live in `hypr/.config/hypr/hyprland.conf`.
- KVM nested virtualization is enabled via `kvm.conf`.

## Mail alerts (`system-mail`)

`/usr/local/bin/system-mail` pipes mail through `msmtp` as `system@joar.me`.
msmtp needs its own account config (`~/.msmtprc` or `/etc/msmtprc`) with
credentials — not checked in.

Consumers:
- `~/scripts/boot_notify.sh` — mails on boot (crontab `@reboot`, currently disabled)
- `~/scripts/system_monitor.sh` — CPU/mem/disk/load/connection alerts, meant for
  a `* * * * *` crontab entry

## Crontab (user)

Active:

```cron
@reboot rm -rf ~/.cache/spotify
```

Historic/disabled (kept as comments in the live crontab): cloudflare-ddns for
ssh.joar.me (has an API key — never commit the real crontab), protonmail-bridge
autostart (`~/scripts/start_bridge.sh`), boot_notify, and an autossh reverse
tunnel that has since been replaced by `tunnel.service`.

## Services

- `tunnel.service` — autossh reverse tunnel to `tunnel@ssh.joar.me` (port 2222
  back to local sshd). Needs `~/.ssh/id_ed25519_tunnel`.
- `minecraft.service` — needs a `minecraft` user with a server install in
  `/home/minecraft/minecraft_server` (start.sh + server files, not in repo).
- `set-next-hour-rtc-wake.service` — oneshot, arms the RTC to wake at the next
  top of hour (`/usr/local/sbin/set-next-hour-rtc-wake`).
- `container-searxng.service` — **user** unit (stowed via `systemd/`), runs
  SearXNG in podman on 127.0.0.1:8888. Needs `~/searxng/{config,data}`.
  `systemctl --user enable --now container-searxng`.

## NFS

`~/scripts/mount_nfs.sh` mounts `192.168.86.245:/mnt/pool1` on
`~/Documents/fileServer`; Hyprland runs it on session start.

## Misc

- PlatformIO udev rules (`/etc/udev/rules.d/99-platformio-udev.rules`) come
  from upstream:
  `curl -fsSL https://raw.githubusercontent.com/platformio/platformio-core/develop/platformio/assets/system/99-platformio-udev.rules | sudo tee /etc/udev/rules.d/99-platformio-udev.rules`
- WireGuard configs live in `~/Documents/wireguard/*.conf` (secrets, not in
  repo). `wg-down`/`wg-show` in `/usr/local/bin` and the waybar `custom/wg`
  module operate on them.
