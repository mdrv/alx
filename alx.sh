#!/bin/sh
# alx.sh — one-shot entry point for mdrv's Arch Linux toolkit.
# Works in two places:
#   - the Arch ISO  (iso.* tasks: partition, mkfs, mount, pacstrap, bootloader)
#   - the installed system (post-install checklist)
#
#   curl -fsSL https://mdrv.github.io/alx/alx.sh | sh
#
# ALX_BASE points at another copy of the published files (default: GitHub Pages).
set -eu

BASE="${ALX_BASE:-https://mdrv.github.io/alx}"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/alx"
mkdir -p "$cache"
curl -fsSL "$BASE/alx.nu" -o "$cache/alx.nu"

# Inside the archiso the writable overlay (cowspace) is small by default;
# installing nushell into the live env needs more room.
if [ -d /run/archiso ]; then
	mount -o remount,size=4G /run/archiso/cowspace 2>/dev/null ||
		echo "alx: could not grow the cowspace — installing packages into the live env may fail."
fi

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

# The TUI needs a real terminal on stdin. Under `curl … | sh` stdin is the
# script pipe (already consumed), so re-attach it to the controlling tty —
# otherwise key presses leak to the outer shell and the TUI never sees them.
if [ "$(id -u)" -eq 0 ]; then
	if [ -t 0 ] || [ -r /dev/tty ]; then exec nu "$cache/alx.nu" "$@" < /dev/tty
	else echo "alx: no terminal attached — run alx from a real console." >&2; exit 1; fi
fi
if [ -t 0 ] || [ -r /dev/tty ]; then exec sudo nu "$cache/alx.nu" "$@" < /dev/tty
else echo "alx: no terminal attached — run alx from a real console." >&2; exit 1; fi
