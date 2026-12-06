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
# always try the fresh checklist; fall back to the cached copy when the
# network is down (set -eu would otherwise kill the script even though a
# cached alx.nu would run fine)
if curl -fsSL --retry 2 "$BASE/alx.nu" -o "$cache/alx.nu.new" 2>/dev/null; then
	mv "$cache/alx.nu.new" "$cache/alx.nu"
elif [ -f "$cache/alx.nu" ]; then
	echo "alx: download failed — reusing the cached checklist ($cache/alx.nu)."
else
	echo "alx: could not fetch alx.nu and no cached copy exists at $cache/alx.nu." >&2
	exit 1
fi

# Offer the external-SSD pacman cache (mdrv keeps pkg+sync under
# n/pacman/x86_64 on a removable SSD). Without it pacman downloads everything
# over the network. ISO phase only — the boot phase manages its own fstab.
setup_pacman_cache() {
	if findmnt -rn -o SOURCE /var/cache/pacman/pkg >/dev/null 2>&1; then
		echo "alx: pacman cache already bound from SSD."
		return 0
	fi
	ssd=""
	mkdir -p /run/alx-ssd
	for p in $(lsblk -rno NAME,TYPE,FSTYPE,MOUNTPOINT | awk '$2=="part" && $3!="" && $4=="" {print "/dev/"$1}'); do
		mount -o ro "$p" /run/alx-ssd 2>/dev/null || continue
		if [ -d /run/alx-ssd/n/pacman/x86_64/pkg ]; then
			ssd="$p"; umount /run/alx-ssd; break
		fi
		umount /run/alx-ssd
	done
	if [ -z "$ssd" ]; then
		echo "alx: no SSD carrying n/pacman/x86_64 — pacman will download from the network."
		return 0
	fi
	printf 'alx: pacman cache found on %s — bind it now? [Y/n] ' "$ssd"
	read -r ans < /dev/tty 2>/dev/null || ans=Y
	case "$ans" in n*|N*)
		echo "alx: skipped — network install."
		return 0
		;;
	esac
	mount "$ssd" /run/alx-ssd &&
	mkdir -p /n /var/cache/pacman/pkg /var/lib/pacman/sync &&
	mount --bind /run/alx-ssd/n /n &&
	mount --bind /n/pacman/x86_64/pkg /var/cache/pacman/pkg &&
	mount --bind /n/pacman/x86_64/sync /var/lib/pacman/sync &&
	echo "alx: pacman cache bound from $ssd (downloads land on the SSD)." || {
		umount /run/alx-ssd 2>/dev/null
		echo "alx: cache bind failed — continuing online (network install)."
	}
}

# Inside the archiso the writable overlay (cowspace) is small by default;
# installing nushell into the live env needs more room.
if [ -d /run/archiso ]; then
	mount -o remount,size=4G /run/archiso/cowspace 2>/dev/null ||
		echo "alx: could not grow the cowspace — installing packages into the live env may fail."
	setup_pacman_cache || true
fi

if ! command -v nu >/dev/null 2>&1; then
	NU_BIN=""
	# Which nushell build? ALX_NU_VARIANT=musl|gnu|pacman skips the menu.
	# musl: static, zero deps, default. gnu: static but glibc's faster
	# allocator — try it if the TUI feels sluggish on musl. pacman: repo
	# install (on the ISO a -Syu pulls kernel+firmware, 300+ MB).
	# A previous run's extraction is reused, verified with --version so an
	# interrupted download cannot poison the next run; each tarball
	# unpacks into its own nu-*-musl / nu-*-gnu directory, so both
	# variants can live side by side in the cache.
	VARIANT="${ALX_NU_VARIANT:-}"
	if [ -z "$VARIANT" ] && [ "$(uname -m)" = x86_64 ]; then
		echo "alx: nushell is not installed — which build?"
		echo "  1) static musl   ~90 MB, cached, no pacman  (default)"
		echo "  2) static gnu    ~90 MB, cached, glibc malloc"
		echo "  3) pacman        repo install; on the ISO pulls kernel+firmware"
		printf 'choice [1-3, enter = 1]: '
		read -r ans < /dev/tty 2>/dev/null || ans=1
		case "$ans" in
			2) VARIANT=gnu ;;
			3) VARIANT=pacman ;;
			*) VARIANT=musl ;;
		esac
	fi
	case "$VARIANT" in
	pacman)
		NU_BIN=""
		;;
	*)
		for cand in "$cache"/nu-*-"$VARIANT"*/nu; do
			if [ -x "$cand" ] && "$cand" --version >/dev/null 2>&1; then
				NU_BIN="$cand"
				echo "alx: reusing the cached static nushell ($NU_BIN)."
				break
			fi
		done
		if [ -z "$NU_BIN" ]; then
			NU_URL="${ALX_NU_URL:-https://github.com/nushell/nushell/releases/download/0.117.0/nu-0.117.0-x86_64-unknown-linux-$VARIANT.tar.gz}"
			echo "alx: fetching the static nushell ($VARIANT) — no pacman needed…"
			if curl -fSL --retry 3 -o "$cache/nu.tar.gz" "$NU_URL" &&
				tar -xzf "$cache/nu.tar.gz" -C "$cache"; then
				NU_BIN=$(echo "$cache"/nu-*-"$VARIANT"*/nu | head -n1)
				chmod +x "$NU_BIN"
				rm -f "$cache/nu.tar.gz"
			else
				echo "alx: static nushell download failed — falling back to pacman."
			fi
		fi
		;;
	esac
	if [ -z "$NU_BIN" ]; then
		echo "alx: installing nushell (pacman -Syu: a bare -Sy is a partial upgrade —"
		echo "     on a pinned live env whose repo moved on, nushell's deps cannot resolve)…"
		if [ "$(id -u)" -eq 0 ]; then
			pacman -Syu --needed --noconfirm nushell ||
				pacman -Sy --needed --noconfirm nushell
		else
			sudo pacman -Syu --needed --noconfirm nushell ||
				sudo pacman -Sy --needed --noconfirm nushell
		fi || {
			echo "alx: pacman could not install nushell." >&2
			echo "     on a brand-new system run:  pacman-key --init && pacman-key --populate archlinux" >&2
			exit 1
		}
		NU_BIN="nu"
	fi
else
	NU_BIN="nu"
fi

# The checklist file is cached — the TUI is optional. Every task id is
# addressable from the CLI; args pass straight through ("$@" below), so
#   curl -fsSL https://mdrv.github.io/alx/alx.sh | sh -s -- list --state todo
# works too. Keep quiet when args are given: the output is piped.
if [ "$#" -eq 0 ]; then
	echo "alx: cached in $cache — alx.nu runs without this wrapper too:"
	echo "    sudo nu $cache/alx.nu list    # --state todo|done|blocked|partial · --group · --nuon"
	echo "    sudo nu $cache/alx.nu plan <id>          # what a task would do"
	echo "    sudo nu $cache/alx.nu run <id> key=value …   # one task, form args"
	echo "    sudo nu $cache/alx.nu seq <id>… [key=value …]  # ordered queue · --help for all"
fi

# Mode pick — only when run bare (args = machine passthrough, stay quiet).
# ALX_MODE=wizard|tui|help skips the prompt.
MODE="${ALX_MODE:-}"
if [ "$#" -eq 0 ] && [ -z "$MODE" ] && { [ -t 0 ] || [ -r /dev/tty ]; }; then
	printf 'alx: 1) wizard (Enter)  2) TUI  3) CLI help: '
	read -r MODE < /dev/tty || MODE=""
fi
case "$MODE" in
	tui|2)
		set -- "$@" tui ;;
	help|3)
		echo "alx CLI (tanpa TUI):"
		echo "  sudo nu $cache/alx.nu next                          # the wizard: one task at a time"
		echo "  sudo nu $cache/alx.nu list [--state todo|done|blocked|partial] [--group iso] [--nuon]"
		echo "  sudo nu $cache/alx.nu plan <id>                     # print the plan without running"
		echo "  sudo nu $cache/alx.nu run <id> key=value … [--edit] # one task · --edit opens \$EDITOR"
		echo "  sudo nu $cache/alx.nu seq <id>… [key=value …]       # ordered queue"
		echo "  sudo nu $cache/alx.nu check · reset-skip <id|all> · tui"
		exit 0 ;;
esac

# The TUI needs a real terminal on stdin. Under `curl … | sh` stdin is the
# script pipe (already consumed), so re-attach it to the controlling tty —
# otherwise key presses leak to the outer shell and the TUI never sees them.
if [ "$(id -u)" -eq 0 ]; then
	if [ -t 0 ] || [ -r /dev/tty ]; then exec "$NU_BIN" "$cache/alx.nu" "$@" < /dev/tty
	else echo "alx: no terminal attached — run alx from a real console." >&2; exit 1; fi
fi
if [ -t 0 ] || [ -r /dev/tty ]; then exec sudo "$NU_BIN" "$cache/alx.nu" "$@" < /dev/tty
else echo "alx: no terminal attached — run alx from a real console." >&2; exit 1; fi
