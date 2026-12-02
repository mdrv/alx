#!/bin/sh
# alx.sh — one-shot entry point for mdrv's Arch Linux post-install checklist.
# The only shell in the project: make sure nushell exists, then hand over to alx.nu.
#
#   curl -fsSL https://mdrv.github.io/alx/alx.sh | sh
#
# ALX_BASE points at another copy of the published files (default: GitHub Pages).
set -eu

BASE="${ALX_BASE:-https://mdrv.github.io/alx}"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/alx"
mkdir -p "$cache"
curl -fsSL "$BASE/alx.nu" -o "$cache/alx.nu"

if ! command -v nu >/dev/null 2>&1; then
	echo "alx: installing nushell…"
	if [ "$(id -u)" -eq 0 ]; then
		pacman -Sy --needed --noconfirm nushell
	else
		sudo pacman -Sy --needed --noconfirm nushell
	fi || {
		echo "alx: pacman could not install nushell." >&2
		echo "     on a brand-new system run:  pacman-key --init && pacman-key --populate archlinux" >&2
		exit 1
	}
fi

if [ "$(id -u)" -eq 0 ]; then
	exec nu "$cache/alx.nu"
fi
exec sudo nu "$cache/alx.nu"
