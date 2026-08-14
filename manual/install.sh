#!/usr/bin/env bash
# Install the root-owned half of this machine's setup.
#
#   ./install.sh          dry run - show what would change (no root needed)
#   sudo ./install.sh -y  install
#
# Everything here is a file we own, so it is safe to overwrite. Stock configs
# are deliberately not shipped. See ../setup/machine-setup.md for the steps
# that are not files (users, crontab, services, msmtp).

set -uo pipefail
cd "$(dirname "$(readlink -f "$0")")"

APPLY=""
[[ ${1:-} == "-y" || ${1:-} == "--apply" ]] && APPLY=1

FILES=(
    "usr/local/bin/system-mail                        0755"
    "usr/local/bin/get_email                          0755"
    "usr/local/bin/wg-down                            0755"
    "usr/local/bin/wg-show                            0755"
    "usr/local/sbin/set-next-hour-rtc-wake            0755"
    "etc/systemd/system/tunnel.service                0644"
    "etc/systemd/system/minecraft.service             0644"
    "etc/systemd/system/set-next-hour-rtc-wake.service 0644"
    "etc/modprobe.d/blacklist.conf                    0644"
    "etc/modprobe.d/nouveau.conf                      0644"
    "etc/modprobe.d/nvidia.conf                       0644"
    "etc/modprobe.d/kvm.conf                          0644"
)

[[ -z $APPLY ]] && echo -e "DRY RUN - nothing will be written. Re-run as: sudo $0 -y\n"

for entry in "${FILES[@]}"; do
    read -r rel mode <<< "$entry"
    dst=/$rel
    if [[ -e $dst ]] && cmp -s "$rel" "$dst"; then
        printf '  ok        %s\n' "$dst"
    elif [[ -z $APPLY ]]; then
        printf '  %-9s %s\n' "$([[ -e $dst ]] && echo CHANGED || echo NEW)" "$dst"
        [[ -e $dst ]] && diff -u "$dst" "$rel" | sed 's/^/      /' | head -20
    else
        install -Dm"$mode" "$rel" "$dst" && printf '  written   %s\n' "$dst"
    fi
done

if [[ -n $APPLY ]]; then
    systemctl daemon-reload
    echo
    echo "Installed. Enable services by hand as needed:"
    echo "  systemctl enable --now tunnel.service"
    echo "  systemctl enable --now minecraft.service   # needs the minecraft user, see ../setup/machine-setup.md"
else
    echo
    echo "Nothing was written. Re-run as: sudo $0 -y"
fi
