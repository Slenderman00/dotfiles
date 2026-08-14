#!/usr/bin/env bash
# Stow only the real stow packages - the other top-level dirs (manual/,
# templates/, packages/, docs/, modemmanager/) are NOT stow packages and
# must never be passed to stow.
set -eu
cd "$(dirname "$(readlink -f "$0")")"
PACKAGES=(hypr kitty nvim waybar bin shell)
stow -v --target="$HOME" "$@" "${PACKAGES[@]}"
