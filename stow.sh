#!/usr/bin/env bash
# Stow only the real stow packages - the other top-level dirs (manual/,
# packages/, setup/) are NOT stow packages and must never be passed to stow.
set -eu
cd "$(dirname "$(readlink -f "$0")")"
PACKAGES=(hypr kitty nvim waybar shell scripts systemd)
stow -v --target="$HOME" "$@" "${PACKAGES[@]}"
