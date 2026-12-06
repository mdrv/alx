# alx — Arch Linux installer + post-install checklist (mdrv)

One command, two phases. On the Arch ISO it installs the whole system onto a disk you
pick (partition → btrfs subvolumes → mount → pacstrap → Limine); after the first reboot
it finishes the fresh install (hostname, locale, user, snapshots, dotfiles…). A Nushell
TUI lists every task, shows what is already done, and runs what is not — with the exact
plan shown before anything touches the system.

```sh
curl -fsSL https://mdrv.github.io/alx/alx.sh | sh
```

No `git`, no clone: the script downloads `alx.nu`, installs nushell if it is missing
and runs the checklist as root. Nushell comes from the **static musl build**
(x86_64, ~90 MB from GitHub releases — no repo sync, no keyring, no `-Syu`
pulling kernel+firmware; override with `ALX_NU_URL`), falling back to pacman
when the download fails or on non-x86_64. The extraction is cached in
`~/.cache/alx` and reused — it downloads once. Prefer another build? Pick
`2` (static gnu — glibc's faster allocator, worth trying if the TUI feels
sluggish) or `3` (pacman) at the prompt, or set `ALX_NU_VARIANT=gnu|pacman`
to skip the menu. Both static variants are cached side by side.
On the ISO it first enlarges the cowspace so nushell
fits. Run it again any time — every task is checked first, so finished work is simply
reported as `✓ done`; after a reboot back into the ISO your answers are restored from
`/mnt/etc/alx/iso.nuon` and the remaining tasks resume where they stopped.

The TUI needs a real terminal on stdin: when you start it with `curl … | sh`
from inside an interactive shell, `alx.sh` re-attaches stdin to `/dev/tty`
(key presses used to leak to the outer shell otherwise).

## Two phases, one entry point

alx detects where it runs: inside the archiso (overlay root / `/run/archiso`) it shows
the `iso.*` tasks; on an installed system it shows the post-install ones.

| group     | phase | tasks                                                                                                         |
| --------- | ----- | ------------------------------------------------------------------------------------------------------------- |
| preflight | ISO   | clock (HTTP-Date skew), network, UEFI 64-bit, RAM — hard gates, the TUI refuses to start past them            |
| iso       | ISO   | disk pick¹, partition (sgdisk: ESP 1 GiB + rest), fs (labels `ESP`/`ALX`), 12 subvolumes, mounts with         |
|           |       | final options, swapfile (`btrfs mkswapfile`), firmware vendor scan → editable list, SSD pacman cache², fstab  |
|           |       | (genfstab → mount picker³), root/user password, optional sshd, unmount + reboot hint                          |
| base      | boot  | pacman-key, hostname, timezone, locale, vconsole, user + groups, sudoers (`%wheel`), NetworkManager,          |
|           |       | base packages, firmware¹, passwords¹, wifi¹                                                                   |
| storage   | boot  | swapfile, `/etc/fstab`¹, fstab mount options¹, `/db` NOCOW, subvolume `@z`, data roots `/g /m /n /o /c /x /z` |
| boot      | boot  | Limine EFI binary (+ pacman hook re-copying it), NVRAM entry at BootOrder[0], single-entry `limine.conf`      |
| snapshots | boot  | `/usr/local/bin/snapshot.nu`, cronie + root crontab (7 daily, 2 weekly)                                       |
| mirrors   | boot  | fastest mirrors via reflector (global rate-sort)                                                              |
| mdrv      | boot  | `[mdrv]` pacman repository (mdrv.github.io/alarm), paru, u27 dotfiles + `~/.u.nuon`                           |

¹ `iso.disk` never accepts a free-typed device: it refuses the ISO medium itself,
disks with mounted partitions, disks under 20 GiB — and asks you to re-type the device
name before wiping. Passwords are typed hidden, stashed in tmpfs (`/run/alx`, mode
0600), fed to `chpasswd` through stdin inside the chroot and deleted right after.

² `iso.cache` scans partitions for `n/pacman/x86_64/{pkg,sync}` and binds the
external SSD into `/mnt` so pacstrap reads/writes your persistent cache; `alx.sh`
offers the same bind for the live env before installing nushell (default yes).
³ the fstab step no longer trusts `genfstab` blindly: before the queue runs, a
TUI dialog lists the planned mounts — toggle with space, accept with enter;
enter on an empty selection keeps the 13 core mounts and drops the SSD
binds. Only the kept lines are written to `/mnt/etc/fstab`; headless
`--run-seq` (and `q`) use the same default keep, so unexpected genfstab
lines never leak through.

⁴ on the ISO the target disk is asked up front with a picker dialog before
the TUI opens (lsblk candidates with size/model; the ISO medium is hidden;
mounted or <20 GiB disks are flagged in the note column; `s`/`q` skips and
leaves the DISK textbox editable). `ALX_DISK` still bypasses the prompt.
The tasks table is a single column; each task name carries a flag prefix
(status glyph ✓ done ◐ part ✗ todo » run, then a prio digit) — the tui
plugin splits width evenly across columns with no size control, so one
column is what gives the task name the full table. The prio digit: `1` gate (preflights, wifi),
`2` core (ISO build steps, base config, storage, mirrors before pacstrap),
`3` boot (bootloader), `4` extra (snapshots, mdrv; mirrors when booted),
`5` last (passwd/sshd/finish; sshd optional). Rows stay in execution
order — the flag classifies, it does not re-sort. `mirrors.reflector` runs
between `iso.cache` and `iso.pacstrap` so the kernel+firmware download goes
through a freshly ranked mirrorlist; task details live in the preview pane
(highlight a row), not in the table.

The ISO layout is fixed by design: GPT, ESP 1 GiB at `/boot`, btrfs root with
`@ @home @db @log @snapshots @swap @g @m @o @c @x @z`, `Asia/Jakarta`, `en_US.UTF-8` +
`ja_JP.UTF-8`, keymap `us`, groups `wheel,realtime,uucp,systemd-journal`. Per-device
tweaks belong in `~/.u.nuon` and the u27 dotfiles afterwards.

## The wizard (default)

Bare `nu alx.nu` (or `alx next`) walks the queue one task at a time — the
frontier is the first task whose dependencies are all done and whose check
still fails. Dependencies that are not done yet are never even checked:
their rows show `-` / `blocked` instead of `✗`. Checks run once per task
proposal, so each step answers in about a second instead of a full-table
rescan.

```
── next: iso.disk — partition DISK (WIPES IT)
   sgdisk --zap-all <disk>; ESP 1 GiB (ef00) + root, rest
   state todo · missing tools: sgdisk
   y jalankan · e edit plan · v lihat plan · s skip · a jalankan semua sisa · q keluar
```

| key | action                                                                                    |
| --- | ----------------------------------------------------------------------------------------- |
| `y` | run this task (special flows keep their guards: wipe confirm, passwords, fstab keep-list) |
| `e` | edit the plan text in `$EDITOR` first, then run the edited version once (never persisted) |
| `v` | show the plan text                                                                        |
| `s` | skip this task — persisted in prefs until `alx reset-skip <id\|all>` opens it again       |
| `a` | run all remaining tasks, stop at the first failure (never edits)                          |
| `q` | quit (summary shows done / skipped / left, and a reboot hint at `iso.finish`)             |

Execution is foreground and streaming: `== id: task` headers, per-step lines,
`✓ id — 3s · log /tmp/alx/<id>.log` at the end. Nothing detaches, so Ctrl-C
is bounded to the current task. The plan text under `e` is the real renderer
output — lines run via `sh -c` in task context, and `## chroot` /
`## as <user>` comment directives carry chroot/user context; saving empty
aborts instead of running.

## TUI (`alx tui`)

The full-screen TUI is frozen here — it lost the default slot but keeps
working for people who prefer the table view.

| key           | action                                                                                                   |
| ------------- | -------------------------------------------------------------------------------------------------------- |
| `↑ ↓` / `j k` | move                                                                                                     |
| `space`       | pick tasks (checkbox)                                                                                    |
| `enter`       | details of the highlighted task (plan + form; runs it from there); with picked tasks: confirm + run them |
| `x`           | run the checked tasks now (or the highlighted one)                                                       |
| `b`           | open the details of the next task the queue needs (`n` is reserved by the task table)                    |
| `/`           | filter the list                                                                                          |
| `r`           | re-run every check                                                                                       |
| `tab`         | move between the settings fields and the list                                                            |
| `q`           | quit                                                                                                     |

Wizard skips are invisible in the TUI list except through the `state`
column (`skipped`), and `reset-skip` opens them from either side — both
surfaces read the same prefs.

The fields on top — disk (ISO only), hostname, swap size (GiB), user name — drive every
plan that depends on them. Edit one, press `enter` in it, and the list is rechecked
with the new value. `ALX_HOSTNAME`, `ALX_SWAP`, `ALX_USER` and `ALX_DISK` preset them.

Picked tasks run sequentially in one detached process (`--run-seq`): first failure
stops the queue, every task keeps its log in `/tmp/alx/<task>.log`. Nothing is ever
applied without the confirm step. Every refusal — a blocked task, an unsafe disk,
a typed confirmation that doesn't match — shows up as a dialog with the reason
(they also land in `/tmp/alx/refusals.log`); nothing silently no-ops, and an
aborted password prompt aborts the queue, not the TUI.

## Without the TUI

Every task id works from the command line, in two modes. Script mode:

```sh
sudo nu alx.nu list                        # one row per task: id group task kind prio state blocked detail running last
sudo nu alx.nu list --state todo           # running done blocked partial todo
sudo nu alx.nu list --group iso --nuon     # machine-readable: | from nuon
sudo nu alx.nu plan iso.pacstrap           # what a task would do, as commands
sudo nu alx.nu check                       # short status table (legacy --check does the same)
sudo nu alx.nu run base.vconsole keymap=de extra-locales="fr_FR.UTF-8 de_DE.UTF-8"
sudo nu alx.nu run base.locale --edit            # edit the plan text in $EDITOR, then run it once
sudo nu alx.nu seq iso.fs,iso.subvol,iso.mount   # legacy flag form still works
sudo nu alx.nu seq iso.fs iso.subvol iso.mount swap=16   # ids + key=value args
sudo nu alx.nu reset-skip iso.disk               # un-skip (wizard skips land in prefs)
sudo nu alx.nu reset-skip all
```

`run`/`seq` take `key=value` pairs for the same fields the TUI dialogs edit
(`hostname swap user disk timezone locales keymap sudoers_mode firmware_pkgs
pkgs reflector_args` — hyphenated prefs names like `extra-locales` work too).
Values land in the same prefs file the TUI writes, so a value set from the CLI
is prefilled in the TUI dialog and vice versa. `iso.disk` additionally demands
`--confirm <disk>` — the disk name typed back, exactly like the TUI's wipe
confirmation. Passwords are never accepted on the command line.

As a Nushell module the verbs return real values you can pipe:

```nu
use /path/to/alx.nu
alx list --state todo | where kind == apply | select id blocked
alx list --nuon | from nuon | where state == blocked
alx plan base.locale
alx task-run base.vconsole keymap=de
```

Task ids complete with `tab` in that mode. The original long flags
(`--check --plan --run --run-seq --hostname --swap --user --disk`) stay frozen —
legacy spawn paths still send them.

The `curl | sh` wrapper downloads alx.nu into `~/.cache/alx/` (falls back to
the cached copy when the network is down) and prints the path plus the CLI
examples above. With no arguments it then asks which interface you want:
`1` the wizard, `2` the TUI, `3` just print the CLI help — `ALX_MODE=wizard|tui|help`
answers the question without a menu. Passing args skips the menu entirely:
`curl -fsSL https://mdrv.github.io/alx/alx.sh | sh -s -- list --state todo`.

## Developing

```sh
git clone git@github.com:mdrv/alx && cd alx
just check          # nu-check every script (pre-commit)
just test           # engine tests: fixtures, fake lsblk/findmnt, ALX_DRY recording
just fix            # formatting (nufmt for .nu, tidy for toml/md)
just dprint-check   # formatting check (pre-commit)
just secrets        # gitleaks (pre-push)
just publish        # push, then wait until Pages serves the new alx.nu
```

Everything lives in `alx.nu`: each task is a record with a `check` closure (returns a
state + a detail line), a `plan` closure (the steps) and a `hint` for the manual ones.
Steps are `{sh}`, `{ch}` (arch-chroot /mnt on the ISO), `{as: …, sh|ch}` (run as the
user), `{write, content}` and `{append, content, unless}`. `ALX_ROOT=/some/dir` points
every path at a fixture instead of `/`; `ALX_DRY=1 ALX_DRY_LOG=…` records command steps
instead of running them — that is what `scripts/test.nu` builds on.

Before trusting a new ISO stage on real hardware, run it once in QEMU + OVMF.
This gate has been passed: a 30G qcow2 installed end-to-end by the ISO queue
(39/39 tasks, `ALX_QUEUE_EXIT=0`) boots to `alxvm login:` via OVMF → Limine →
kernel (single entry, ucode rides inside the initramfs). Bugs this gate caught,
all fixed: weekly cron schedule with 4 fields, paru build vanishing into the
per-invocation tmpfs `arch-chroot` mounts on `/tmp`, and an empty `root=UUID=`
in limine.conf (blkid cannot parse the bracketed btrfs source
`/dev/vda2[/@]` — use `findmnt -no UUID`).

License: see [LICENSE](LICENSE).
