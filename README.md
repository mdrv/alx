# alx — Arch Linux post-install checklist (mdrv)

One command after `pacstrap` + first boot. A Nushell TUI lists everything a fresh
Arch install of mine still needs, shows what is already done, and runs what is not —
with the exact plan shown before anything touches the system.

```sh
curl -fsSL https://mdrv.github.io/alx/alx.sh | sh
```

No `git`, no clone: the script downloads `alx.nu`, installs nushell if it is missing
(`pacman -Sy --needed nushell`) and runs the checklist as root. Run it again any time —
every task is checked first, so finished work is simply reported as `✓ done`.

## What it checks

| group     | tasks                                                                                        |
| --------- | -------------------------------------------------------------------------------------------- |
| base      | pacman-key, hostname + `/etc/hosts`, timezone, locale, vconsole, user + groups, passwords¹   |
|           | sudoers (`%wheel`), NetworkManager, wifi¹, base packages, firmware¹                          |
| storage   | swapfile (NOCOW on `@swap`), `/etc/fstab` filled¹, fstab mount options¹, `/db` NOCOW,        |
|           | subvolume `@z` at `/z`, data roots `/g /m /n /o /c /x /z` owned by the user                  |
| boot      | Limine EFI binary, NVRAM entry, `limine.conf` (ucode first, `rootflags=subvol=@`), initramfs |
| snapshots | `/usr/local/bin/snapshot.nu`, cronie + root crontab (7 daily, 2 weekly)                      |
| mirrors   | Indonesian mirrors via reflector                                                             |
| mdrv      | `[mdrv]` pacman repository (mdrv.github.io/alarm), paru, u27 dotfiles + `~/.u.nuon`          |

¹ checked only — the preview tells you what to do by hand (passwords, wifi, firmware
subpackage choice, `fstab`). Boot, mirror and paru tasks are x86_64 only; on aarch64
they are left out of the list.

## Keys

| key           | action                                                  |
| ------------- | ------------------------------------------------------- |
| `↑ ↓` / `j k` | move                                                    |
| `space`       | pick tasks (checkbox)                                   |
| `enter`       | confirm + run the picked tasks (or the highlighted one) |
| `/`           | filter the list                                         |
| `r`           | re-run every check                                      |
| `tab`         | move between the settings fields and the list           |
| `q`           | quit                                                    |

The three fields on top — hostname, swap size (GiB), user name — drive every plan that
depends on them. Edit one, press `enter` in it, and the list is rechecked with the new
value. `ALX_HOSTNAME`, `ALX_SWAP` and `ALX_USER` preset them.

Tasks run detached (`setsid`), one after another, with output streamed into the
`output` pane; the list refreshes on its own and a failed task keeps its log in
`/tmp/alx/<task>.log`. Nothing is ever applied without the confirm step.

## Without the TUI

```sh
sudo nu alx.nu                   # the TUI
sudo nu alx.nu --check           # the table, printed, and exit
sudo nu alx.nu --plan base.user  # what a task would do, as commands
sudo nu alx.nu --run base.user   # do it (used by the TUI itself)
```

## Developing

```sh
git clone git@github.com:mdrv/alx && cd alx
just check          # nu-check every script (pre-commit)
just dprint-check   # formatting (pre-commit; nufmt for .nu, tidy for toml/md)
just secrets        # gitleaks (pre-push)
just publish        # push, then wait until Pages serves the new alx.nu
```

Everything lives in `alx.nu`: each task is a record with a `check` closure (returns a
state + a detail line), a `plan` closure (the steps) and a `hint` for the manual ones.
`ALX_ROOT=/some/dir nu alx.nu --check` points every path at a fixture instead of `/`.

License: see [LICENSE](LICENSE).
