#!/usr/bin/env bash
# Install the root-owned half of this machine's setup.
#
#   ./install.sh          dry run - show what would change (no root needed)
#   sudo ./install.sh -y  install
#
# Everything here is a drop-in we own, so it is safe to overwrite. Stock
# configs are deliberately not shipped: where a setting was needed, it lives
# in a *.d/ drop-in instead. See ../setup/fresh-install.md for the steps that
# are not files (bootloader, kernel cmdline, locale, services).

set -uo pipefail
cd "$(dirname "$(readlink -f "$0")")"

APPLY=""
[[ ${1:-} == "-y" || ${1:-} == "--apply" ]] && APPLY=1

FILES=(
    "usr/local/sbin/quectel-wwan-fix.sh                 0755"
    "usr/local/bin/uki-rollback                         0755"
    "etc/systemd/system/wwan-modem-fix.service          0644"
    "etc/udev/rules.d/99-disable-em160-rp-wakeup.rules  0644"
    "etc/udev/rules.d/99-disable-snsl0028-wakeup.rules  0644"
    "etc/NetworkManager/dispatcher.d/99-wwan-fix-route  0755"
    "etc/modprobe.d/disable-uas.conf                    0644"
    "etc/pacman.d/hooks/05-uki-rollback.hook            0644"
    "etc/systemd/zram-generator.conf                    0644"
    "etc/systemd/logind.conf.d/10-lid.conf              0644"
    "etc/ssh/sshd_config.d/10-hardening.conf            0644"
    "etc/tlp.d/01-charge-thresholds.conf                0644"
    "etc/systemd/network/20-ethernet.network            0644"
    "etc/systemd/network/20-wlan.network                0644"
    "etc/systemd/network/20-wwan.network                0644"
    "etc/mkinitcpio.d/linux.preset                      0644"
    "etc/mkinitcpio.d/linux-lts.preset                  0644"
    "etc/mkinitcpio.d/linux-zen.preset                  0644"
)

SLEEP_HOOK=/usr/lib/systemd/system-sleep/quectel-wwan-suspend.sh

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

if [[ $(readlink -f "$SLEEP_HOOK" 2>/dev/null) == /usr/local/sbin/quectel-wwan-fix.sh ]]; then
    printf '  ok        %s\n' "$SLEEP_HOOK"
elif [[ -z $APPLY ]]; then
    printf '  NEW       %s -> /usr/local/sbin/quectel-wwan-fix.sh\n' "$SLEEP_HOOK"
else
    ln -sfn /usr/local/sbin/quectel-wwan-fix.sh "$SLEEP_HOOK" &&
        printf '  linked    %s\n' "$SLEEP_HOOK"
fi

if [[ -n $APPLY ]]; then
    systemctl daemon-reload
    udevadm control --reload-rules
    systemctl enable wwan-modem-fix.service
    echo
    echo "Installed. Still to do by hand: see ../setup/fresh-install.md"
else
    echo
    echo "Nothing was written. Re-run as: sudo $0 -y"
fi
