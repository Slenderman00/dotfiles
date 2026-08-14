# Bringing up a fresh X1 Carbon Gen 12

The repo holds the parts that are hard to rediscover. These are the steps that
are not files. Assumes a standard Arch install is already booted.

## 1. Disk layout this config assumes

Btrfs on `/dev/nvme0n1p2` with subvolumes `@` (root), `@home`, `@pkg`
(`/var/cache/pacman/pkg`) and `@log` (`/var/log`), mounted with
`compress=zstd:3,ssd,discard=async,space_cache=v2`.

The ESP is mounted at **`/boot`**, not `/boot/efi`, and needs to be **≥1 GiB** —
the UKIs are ~40 MB each, three kernels are installed, and the rollback hook
keeps a fourth copy.

## 2. Packages

```bash
pacman -S --needed - < packages/pkglist-explicit.txt
# AUR (yay bootstrapped by hand first):
yay -S --needed - < packages/pkglist-aur.txt
```

`packages/pkglist-aur.txt` includes `lenovo-wwan-unlock`, which is required to
get the modem out of its factory-locked state on Lenovo hardware.

## 3. Boot: systemd-boot with unified kernel images

There are no loader entries — systemd-boot auto-discovers the UKIs in
`/boot/EFI/Linux/`.

```bash
bootctl install
printf 'timeout 3\n' > /boot/loader/loader.conf

# Kernel command line, baked into every UKI
sed "s|%%ROOT_PARTUUID%%|$(blkid -s PARTUUID -o value /dev/nvme0n1p2)|" \
    templates/kernel-cmdline.template | grep -v '^#' > /etc/kernel/cmdline

# mkinitcpio: this setup uses the busybox hooks, not the systemd ones
sed -i 's/^HOOKS=.*/HOOKS=(base udev autodetect microcode modconf kms keyboard keymap consolefont block filesystems fsck)/' \
    /etc/mkinitcpio.conf
```

`manual/install.sh` lays down the three `mkinitcpio.d` presets that redirect
output to `default_uki=/boot/EFI/Linux/arch-<flavour>.efi`. After that:

```bash
mkinitcpio -P
```

The `05-uki-rollback.hook` pacman hook then keeps `arch-linux-lts-rollback.efi`
on the ESP — a previous, self-contained kernel (kernel + initramfs + microcode)
that stays bootable from the menu if an update leaves the machine unbootable.
`uki-rollback status` shows both copies; `uki-rollback hold` freezes the good
one while recovering.

## 4. Root-owned files

```bash
sudo manual/install.sh      # dry run
sudo manual/install.sh -y
```

## 5. Locale and keyboard

```bash
localectl set-x11-keymap no pc105 "" terminate:ctrl_alt_bksp
```

## 6. Services

```bash
systemctl enable --now \
  NetworkManager NetworkManager-dispatcher ModemManager \
  systemd-networkd systemd-resolved systemd-timesyncd \
  iwd bluetooth thermald tlp udisks2 sshd docker \
  lenovo-cfgservice wwan-modem-fix
```

Both NetworkManager and systemd-networkd run: the `20-*.network` files in
`manual/etc/systemd/network/` only set per-interface-type route metrics
(ethernet 100, wifi 600, wwan 700) so the modem is always the last resort.

User session units (pipewire, wireplumber, gnome-keyring, xdg-user-dirs) come
up on their own once the desktop packages are installed.

## 7. Modem

Build ModemManager from the fork and apply `modemmanager/patches/` — the distro
package must stay uninstalled. See the repo README.

## 8. Home directory

```bash
./stow.sh
```

## 9. Fill in the templates

`templates/` holds the files whose contents are specific to a given machine or
network. Copy each one to its real path and substitute the `%%PLACEHOLDERS%%`;
the header comment in each says where it goes.
