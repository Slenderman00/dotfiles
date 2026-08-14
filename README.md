# dotfiles — stationary lab machine

Branch `main`: the stationary desktop — Arch, Hyprland on NVIDIA, dual monitors
(DP-4 portrait + DP-2 ultrawide). Laptop-specific setup lives on the
`x1carbon-gen12` branch.

## Layout

| Directory | What it is | How it gets applied |
|---|---|---|
| `hypr/ kitty/ nvim/ waybar/ shell/ scripts/ systemd/` | stow packages, target `$HOME` | `./stow.sh` — symlinked, so the repo files are the live files |
| `manual/` | Root-owned files, at their absolute paths | `sudo manual/install.sh -y` (dry run without `-y`) |
| `setup/` | The bootstrap steps that are commands, not files | read it |
| `packages/` | `pacman -Qqe` / `-Qqm` manifests | `pacman -S --needed - < packages/pkglist-explicit.txt` |

`stow *` does not work here — it would try to stow `manual/` into `$HOME`. Use
`./stow.sh`, which stows only the real packages.

## Machine-specific bits

- `manual/etc/modprobe.d/` — nouveau blacklist, `nvidia-drm modeset=1`, nested KVM
- `tunnel.service` — autossh reverse tunnel to ssh.joar.me
- `minecraft.service`, `container-searxng.service` (user unit) — see
  [setup/machine-setup.md](setup/machine-setup.md)
- `scripts/` → `~/scripts` — NFS mount, boot/system mail alerts, protonmail-bridge
- `system-mail` + msmtp carry the alert mail; msmtp credentials are not in the repo
