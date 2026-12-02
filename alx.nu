#!/usr/bin/env nu
# alx.nu — Arch Linux post-install checklist (mdrv), Nushell TUI edition.
#
# Runs inside the freshly installed system (first boot, or arch-chroot from
# the ISO) and answers one question per task: is it already done? Status is
# never stored — every task carries a `check` closure that inspects the live
# system, so the same file shows the truth on any machine at any time.
#
#   nu alx.nu              the TUI (as root: sudo nu alx.nu)
#   nu alx.nu --check      one-shot status table, no TUI
#   nu alx.nu --plan id    print what `apply` would do for one task
#   nu alx.nu --run id     internal: execute one task's plan (the TUI spawns this detached)
#
# Task kinds: `apply` (check + plan) and `manual` (check only — the preview
# tells you what to do by hand, e.g. /etc/fstab). Settings (hostname, swap
# size, user) are textbox widgets in the TUI and travel with every plan.
#
# The ISO phase (partitioning, mkfs, subvolumes, pacstrap, genfstab) stays
# in archlinux.md on purpose: disk-wide one-shots with per-machine variables
# do not belong in a check/apply loop.

const SELF = (path self)
const U27_DIST = 'https://github.com/mdrv/u27-dist/releases/latest/download/u27.tar.gz'
const MDRV_SERVER = 'https://mdrv.github.io/alarm'

# /usr/local/bin/snapshot.nu — one call = one subvolume; schedule lives in crontab
# NOTE: the opener must be followed by a newline — a `#` right after `r#'` reads as the closing `'#`.
# The leading newline is stripped when the file is written (see storage.snapshot).
const SNAPSHOT_NU = r#'
#!/usr/bin/env nu
# snapshot.nu — snapshot SATU subvolume + prune per tag.
# Modular: satu pemanggilan = satu subvol; jadwal (daily/weekly)
# ditentukan crontab, bukan di dalam script.
# Pakai: sudo nu /usr/local/bin/snapshot.nu <subvol> <daily|weekly>

const SNAPDIR = '/.snapshots'

def main [
    subvol: string
    tag: string = 'daily'
] {
    if ('/run/snapshot-pause' | path exists) { exit 0 }
    if ($'/run/snapshot-pause-($subvol)' | path exists) { exit 0 }

    let $dst = $"($SNAPDIR)/($subvol)-($tag)-(date now | format date '%F')"
    if ($dst | path exists) {
        print $"skip: ($dst) already exists"
        exit 0
    }

    let $mp = (findmnt -rn -t btrfs -o TARGET,FSROOT
        | lines
        | split column ' ' target fsroot
        | where fsroot == $"/($subvol)"
        | get 0?.target?)
    if ($mp | is-empty) {
        print $"FAIL: subvol ($subvol) not found mounted"
        exit 1
    }

    ^btrfs subvolume snapshot -r $mp $dst

    let $keep = if $tag == 'weekly' { 4 } else { 7 }
    ls $SNAPDIR
        | where name =~ $"^($SNAPDIR)/($subvol)-($tag)-"
        | sort-by name | reverse
        | skip $keep
        | each {|old|
            ^btrfs subvolume delete $old.name
            print $"prune: ($old.name)"
        }

    ^btrfs subvolume sync /
}
'#

const CRON_HEAD = "CRON_TZ=Asia/Jakarta\nSHELL=/bin/nu\n"

const CRON_DAILY = [
    @
    @home
    @db
    @x
    @m
    @c
    @z
]

const CRON_WEEKLY = [@g @o]

const DATA_ROOTS = [
    g
    m
    n
    o
    c
    x
    z
]

const SUBVOLS = [
    @
    @home
    @db
    @log
    @snapshots
    @swap
    @g
    @m
    @o
    @c
    @x
    @z
]

# ---------- helpers ----------

# ALX_ROOT relocates every system path — the fixture hook for tests
def root [] {
    $env.ALX_ROOT? | default ""
}

# system path, rooted through ALX_ROOT
def sp [...parts: string] {
    let base = (root)
    if ($base | is-empty) {
        "/" | path join ...$parts
    } else {
        $base | path join ...$parts
    }
}

# quiet external: trimmed stdout, "" on any failure. Commands are list
# arguments on purpose: nufmt 0.1.6 drops a `--` separator before rest params.
def q [cmd: list<string>] {
    # a missing binary throws at spawn (before `complete` sees anything) — catch that too
    let r = (try {
        run-external ...$cmd | complete
    } catch {|_| 
        {exit_code: 127, stdout: "", stderr: ""}
    })
    if $r.exit_code == 0 {
        $r.stdout | str trim
    } else {
        ""
    }
}

def read-file [p: string] {
    if ($p | path exists) {
        open --raw $p | str trim
    } else {
        ""
    }
}

def file-lines [p: string] {
    if ($p | path exists) {
        open --raw $p | lines
    } else {
        []
    }
}

def has-line [p: string, pattern: string] {
    file-lines $p | any {|l|
        $l =~ $pattern
    }
}

def arch [] {
    q [uname -m]
}

def is-arm [] {
    arch | str starts-with "aarch64"
}

def keyring [] {
    if (is-arm) {
        "archlinuxarm"
    } else {
        "archlinux"
    }
}

def ucode [] {
    if (read-file "/proc/cpuinfo") =~ "AuthenticAMD" {
        "amd-ucode"
    } else {
        "intel-ucode"
    }
}

def log-dir [] {
    "/tmp" | path join "alx"
}

def done-file [id: string] {
    log-dir | path join $"($id).done"
}

def log-file [id: string] {
    log-dir | path join $"($id).log"
}

def is-running [id: string] {
    (log-file $id | path exists) and not (done-file $id | path exists)
}

def any-running [] {
    glob $"(log-dir)/*.log" | any {|f|
        is-running ($f | path parse | get stem)
    }
}

def st [status: string, detail: string] {
    {status: $status, detail: $detail}
}

def has-pkg [pkgs: list<any>, name: string] {
    $pkgs | any {|p|
        $p == $name
    }
}

def missing-pkgs [pkgs: list<any>, want: list<string>] {
    $want | where {|w|
        not ($pkgs | any {|p|
            $p == $w
        })
    }
}

def make-ctx [s: record] {
    {
        s: $s
        arch: (arch)
        pkgs: (q [pacman -Qq] | lines)
    }
}

# ---------- tasks: base ----------

def tasks-base [] {
    [
        {
            id: "base.pacman-key"
            group: "base"
            task: "pacman-key init"
            kind: "apply"
            arch: "any"
            does: "pacman-key --init, --populate <keyring>"
            hint: ""
            check: {|_|
                let keys = (q [pacman-key --list-keys] | lines | where {|l|
                    $l =~ "uid"
                } | length)
                if $keys >= 5 {
                    st "done" $"($keys) keys in the keyring"
                } else {
                    st "todo" $"keyring has ($keys) keys"
                }
            }
            plan: {|_|
                [
                    {sh: "pacman-key --init"}
                    {sh: $"pacman-key --populate (keyring)"}
                ]
            }
        }
        {
            id: "base.hostname"
            group: "base"
            task: "hostname + /etc/hosts"
            kind: "apply"
            arch: "any"
            does: "write /etc/hostname and the 127.0.0.1 line of /etc/hosts"
            hint: ""
            check: {|ctx|
                let now = (read-file (sp etc hostname))
                let hosts_ok = (has-line (sp etc hosts) $'127\.0\.0\.1\s+($ctx.s.hostname)$')
                if $now == $ctx.s.hostname and $hosts_ok {
                    st "done" $ctx.s.hostname
                } else if $now == $ctx.s.hostname {
                    st "partial" "hosts entry missing"
                } else {
                    st "todo" $"is '($now)' — want '($ctx.s.hostname)'"
                }
            }
            plan: {|ctx|
                [
                    {
                        write: (sp etc hostname)
                        content: $"($ctx.s.hostname)\n"
                    }
                    {
                        write: (sp etc hosts)
                        content: $"127.0.0.1\tlocalhost\n::1\t\tlocalhost\n127.0.0.1\t($ctx.s.hostname)\n"
                    }
                ]
            }
        }
        {
            id: "base.timezone"
            group: "base"
            task: "timezone Jakarta"
            kind: "apply"
            arch: "any"
            does: "ln -sf zoneinfo, hwclock --systohc"
            hint: ""
            check: {|_|
                let now = (q [
                    readlink
                    (sp etc localtime)
                ])
                if $now == "/usr/share/zoneinfo/Asia/Jakarta" {
                    st "done" "Asia/Jakarta"
                } else {
                    st "todo" $now
                }
            }
            plan: {|_|
                [
                    {
                        sh: $"ln -sf /usr/share/zoneinfo/Asia/Jakarta (sp etc localtime)"
                    }
                    {sh: "hwclock --systohc"}
                ]
            }
        }
        {
            id: "base.locale"
            group: "base"
            task: "locale en_US + ja_JP"
            kind: "apply"
            arch: "any"
            does: "enable both locales, LANG=en_US.UTF-8, locale-gen"
            hint: ""
            check: {|_|
                let gen = (sp etc locale.gen)
                let en = (has-line $gen "^en_US.UTF-8 UTF-8")
                let ja = (has-line $gen "^ja_JP.UTF-8 UTF-8")
                let conf = (read-file (sp etc locale.conf))
                if $en and $ja and ($conf =~ "LANG=en_US.UTF-8") {
                    st "done" "en_US.UTF-8 + ja_JP.UTF-8"
                } else {
                    st "todo" $"en=($en) ja=($ja) locale.conf='($conf)'"
                }
            }
            plan: {|_|
                [
                    {
                        append: (sp etc locale.gen)
                        content: "en_US.UTF-8 UTF-8\n"
                        unless: "^en_US.UTF-8 UTF-8"
                    }
                    {
                        append: (sp etc locale.gen)
                        content: "ja_JP.UTF-8 UTF-8\n"
                        unless: "^ja_JP.UTF-8 UTF-8"
                    }
                    {
                        write: (sp etc locale.conf)
                        content: "LANG=en_US.UTF-8\n"
                    }
                    {sh: "locale-gen"}
                ]
            }
        }
        {
            id: "base.vconsole"
            group: "base"
            task: "vconsole KEYMAP=us"
            kind: "apply"
            arch: "any"
            does: "write /etc/vconsole.conf"
            hint: ""
            check: {|_|
                if (has-line (sp etc vconsole.conf) "^KEYMAP=us") {
                    st "done" "us"
                } else {
                    st "todo" "missing"
                }
            }
            plan: {|_|
                [
                    {
                        write: (sp etc vconsole.conf)
                        content: "KEYMAP=us\n"
                    }
                ]
            }
        }
        {
            id: "base.user"
            group: "base"
            task: "user + groups"
            kind: "apply"
            arch: "any"
            does: "useradd -m with wheel,realtime,uucp,systemd-journal; add missing groups"
            hint: ""
            check: {|ctx|
                let groups = q [id -Gn $ctx.s.user] | split row " "
                if ($groups | is-empty) {
                    st "todo" $"user ($ctx.s.user) missing"
                } else {
                    let miss = (missing-pkgs $groups [wheel realtime uucp systemd-journal])
                    if ($miss | is-empty) {
                        st "done" ($groups | str join ",")
                    } else {
                        st "partial" $"missing groups: ($miss | str join ',')"
                    }
                }
            }
            plan: {|ctx|
                let u = $ctx.s.user
                let groups = q [id -Gn $u] | split row " "
                if ($groups | is-empty) {
                    [
                        {
                            sh: $"useradd -m -G wheel,realtime,uucp,systemd-journal ($u)"
                        }
                    ]
                } else {
                    let miss = (missing-pkgs $groups [wheel realtime uucp systemd-journal])
                    if ($miss | is-empty) {
                        []
                    } else {
                        [
                            {sh: $"usermod -aG ($miss | str join ',') ($u)"}
                        ]
                    }
                }
            }
        }
        {
            id: "base.passwd"
            group: "base"
            task: "passwords set"
            kind: "manual"
            arch: "any"
            does: ""
            hint: "Passwords are typed by hand, never scripted:\n  passwd\n  passwd <user>"
            check: {|ctx|
                let r = q [passwd -S root] | split row " "
                let u = q [passwd -S $ctx.s.user] | split row " "
                let rp = (($r | length) > 1) and ($r.1 == "P")
                let up = (($u | length) > 1) and ($u.1 == "P")
                if $rp and $up {
                    st "done" "root + user"
                } else {
                    st "todo" $"root=($rp) user=($up)"
                }
            }
            plan: {|_| [] }
        }
        {
            id: "base.sudoers"
            group: "base"
            task: "sudoers: %wheel"
            kind: "apply"
            arch: "any"
            does: "uncomment %wheel ALL=(ALL:ALL) ALL, visudo -c"
            hint: ""
            check: {|_|
                if (has-line (sp etc sudoers) '^%wheel ALL=\(ALL:ALL\) ALL') {
                    st "done" "enabled"
                } else {
                    st "todo" "commented out"
                }
            }
            plan: {|_|
                [
                    {sh: $"sed -i 's/^#%wheel/%wheel/' (sp etc sudoers)"}
                    {sh: "visudo -c"}
                ]
            }
        }
        {
            id: "base.networkmanager"
            group: "base"
            task: "NetworkManager enabled"
            kind: "apply"
            arch: "any"
            does: "install + systemctl enable NetworkManager"
            hint: ""
            check: {|ctx|
                let en = (q [systemctl is-enabled NetworkManager])
                if (has-pkg $ctx.pkgs networkmanager) and $en == "enabled" {
                    st "done" "enabled"
                } else {
                    st "todo" $"enabled=($en)"
                }
            }
            plan: {|_|
                [
                    {sh: "pacman -S --needed --noconfirm networkmanager"}
                    {sh: "systemctl enable NetworkManager"}
                ]
            }
        }
        {
            id: "base.wifi"
            group: "base"
            task: "wifi connected"
            kind: "manual"
            arch: "any"
            does: ""
            hint: "Needs the SSID and passphrase by hand:\n  nmcli device wifi list\n  nmcli device wifi connect \"SSID\" --ask"
            check: {|_|
                let s = (q [nmcli -t -f STATE general])
                if $s == "connected" {
                    st "done" "connected"
                } else {
                    st "todo" $s
                }
            }
            plan: {|_| [] }
        }
        {
            id: "base.pkgs"
            group: "base"
            task: "base packages"
            kind: "apply"
            arch: "any"
            does: "pacman -S --needed base linux linux-firmware linux-headers btrfs-progs sudo vim networkmanager <ucode>"
            hint: ""
            check: {|ctx|
                let miss = (missing-pkgs $ctx.pkgs (base-want))
                if ($miss | is-empty) {
                    st "done" "all present"
                } else {
                    st "todo" $"missing: ($miss | str join ' ')"
                }
            }
            plan: {|ctx|
                [
                    {
                        sh: $"pacman -S --needed --noconfirm ((missing-pkgs $ctx.pkgs (base-want)) | str join ' ')"
                    }
                ]
            }
        }
        {
            id: "base.firmware"
            group: "base"
            task: "firmware subpackages"
            kind: "manual"
            arch: "any"
            does: ""
            hint: "lspci -nn | grep -iE 'vga|3d|network'  — the vendor id picks the subpackage:\n  1002: linux-firmware-amdgpu (+ linux-firmware-amd)    10de: nvidia\n  8086: intel    14c3: mediatek    168c: atheros    10ec: realtek    14e4: broadcom\nMissing GPU firmware: boot hangs, journal shows 'Direct firmware load for amdgpu/... failed with error -2'."
            check: {|ctx|
                let subs = ($ctx.pkgs | where {|p|
                    $p =~ "^linux-firmware-"
                })
                if (has-pkg $ctx.pkgs linux-firmware) {
                    st "done" $"metapackage + ($subs | length) subpackages"
                } else if ($subs | length) >= 2 {
                    st "done" ($subs | str join " ")
                } else {
                    st "todo" "no linux-firmware installed"
                }
            }
            plan: {|_| [] }
        }
    ]
}

def base-want [] {
    [
        base
        linux
        linux-firmware
        linux-headers
        btrfs-progs
        sudo
        vim
        networkmanager
        (ucode)
    ]
}

# ---------- tasks: storage ----------

def want-gib [n: int] {
    $n * 1024 * 1024 * 1024
}

# int-or: "" (a failed `q`) becomes the default — `into int` has no --default in 0.117
def int-or [s: string, d: int] {
    if ($s | is-empty) {
        $d
    } else {
        $s | into int
    }
}

def tasks-storage [] {
    [
        {
            id: "storage.swapfile"
            group: "storage"
            task: "swapfile NOCOW @swap"
            kind: "apply"
            arch: "any"
            does: "truncate + chattr +C, dd, mkswap, swapon, fstab line"
            hint: ""
            check: {|ctx|
                let p = (sp swap swapfile)
                let size = (int-or (q [stat -c %s $p]) 0)
                let want = (want-gib $ctx.s.swap)
                let nocow = ((q [lsattr -d $p]) =~ "C")
                let active = ((q [swapon --show=NAME --noheadings] | lines | any {|l|
                    $l =~ "swapfile"
                }))
                let fs = (has-line (sp etc fstab) "^/swap/swapfile\\s")
                let gib = $size / 1073741824 | into int
                if $size == $want and $nocow and $active and $fs {
                    st "done" $"($gib) GiB, NOCOW, active"
                } else {
                    st "partial" $"size=($gib)G want=($ctx.s.swap)G nocow=($nocow) active=($active) fstab=($fs)"
                }
            }
            plan: {|ctx|
                let p = (sp swap swapfile)
                let size = (int-or (q [stat -c %s $p]) 0)
                let want = (want-gib $ctx.s.swap)
                let nocow = ((q [lsattr -d $p]) =~ "C")
                let mib = ($ctx.s.swap * 1024)
                mut steps = []
                if $size != $want or not $nocow {
                    $steps = ($steps ++ [
                        {sh: "swapoff /swap/swapfile || true"}
                        {sh: "truncate -s 0 /swap/swapfile"}
                        {sh: "chattr +C /swap/swapfile"}
                        {sh: $"dd if=/dev/zero of=/swap/swapfile bs=1M count=($mib) status=progress"}
                        {sh: "chmod 600 /swap/swapfile"}
                        {sh: "mkswap /swap/swapfile"}
                        {sh: "swapon /swap/swapfile"}
                    ])
                } else {
                    if not ((q [swapon --show=NAME --noheadings] | lines | any {|l|
                        $l =~ "swapfile"
                    })) {
                        $steps = ($steps ++ [
                            {sh: "swapon /swap/swapfile"}
                        ])
                    }
                }
                if not (has-line (sp etc fstab) "^/swap/swapfile\\s") {
                    $steps = (
                        $steps ++ [
                            {
                                append: (sp etc fstab)
                                content: "/swap/swapfile none swap defaults 0 0\n"
                                unless: "^/swap/swapfile\\s"
                            }
                        ]
                    )
                }
                $steps
            }
        }
        {
            id: "storage.fstab"
            group: "storage"
            task: "fstab filled (12 subvols)"
            kind: "manual"
            arch: "any"
            does: ""
            hint: "By hand, it is the one file worth reading before reboot. From the ISO side:\n  genfstab -U /mnt >> /mnt/fstab\n  echo '/swap/swapfile none swap defaults 0 0' >> /mnt/fstab\nThen add the @z line (UUID from blkid):\n  UUID=<uuid> /z btrfs noatime,compress=zstd:1,subvol=@z 0 0\nAnd, when the external SSD is permanent, its bind mount under /n."
            check: {|_|
                let lines = (file-lines (sp etc fstab) | where {|l|
                    not ($l =~ "^\\s*(#|$)")
                })
                if ($lines | is-empty) {
                    st "todo" "empty or missing"
                } else {
                    let miss = ($SUBVOLS | where {|s|
                        not ($lines | any {|l|
                            $l =~ ("subvol=/?" + $s + "(,|\\s|$)")
                        })
                    })
                    let esp = ($lines | any {|l|
                        ($l =~ "vfat") and ($l =~ "/boot|/efi")
                    })
                    let swap = ($lines | any {|l|
                        $l =~ "swapfile"
                    })
                    mut why = []
                    if not ($miss | is-empty) {
                        $why = ($why ++ [
                            ($miss | str join " ")
                        ])
                    }
                    if not $esp { $why = ($why ++ ["ESP"]) }
                    if not $swap { $why = ($why ++ ["swapfile"]) }
                    if ($why | is-empty) {
                        st "done" $"($lines | length) entries, all present"
                    } else {
                        let m = $why | str join ", "
                        st "partial" $"missing: ($m)"
                    }
                }
            }
            plan: {|_| [] }
        }
        {
            id: "storage.mountopts"
            group: "storage"
            task: "fstab mount options"
            kind: "manual"
            arch: "any"
            does: ""
            hint: "Edit fstab, then for each changed mount:\n  systemctl daemon-reload && mount -o remount /<path>\ncompress=zstd:1 applies to data written AFTER the mount."
            check: {|_|
                let lines = (file-lines (sp etc fstab) | where {|l|
                    not ($l =~ "^\\s*(#|$)")
                })
                let compressed = [
                    @
                    @home
                    @log
                    @g
                    @m
                    @o
                    @c
                    @x
                    @z
                ]
                let plain = [@db @snapshots @swap]
                let bad = ($lines | each {|l|
                    let cs = ($compressed | where {|s|
                        $l =~ ("subvol=/?" + $s + "(,|\\s|$)")
                    })
                    let ps = ($plain | where {|s|
                        $l =~ ("subvol=/?" + $s + "(,|\\s|$)")
                    })
                    if not ($cs | is-empty) {
                        if not ($l =~ "compress=zstd:1") {
                            $cs.0 + ": no compress"
                        } else if not ($l =~ "noatime") {
                            $cs.0 + ": no noatime"
                        }
                    } else if not ($ps | is-empty) {
                        if ($l =~ "compress") {
                            $ps.0 + ": compress should be off"
                        }
                    }
                } | where {|x| not ($x | is-empty) })
                if ($lines | is-empty) {
                    st "todo" "fstab empty"
                } else if ($bad | is-empty) {
                    st "done" "as intended"
                } else {
                    st "partial" ($bad | str join ", ")
                }
            }
            plan: {|_| [] }
        }
        {
            id: "storage.nocow-db"
            group: "storage"
            task: "/db is NOCOW"
            kind: "apply"
            arch: "any"
            does: "mkdir -p /db; chattr +C /db"
            hint: ""
            check: {|_|
                if not ((sp db) | path exists) {
                    st "todo" "/db missing"
                } else if (q [
                    lsattr
                    -d
                    (sp db)
                ]) =~ "C" {
                    st "done" "NOCOW"
                } else {
                    st "todo" "copy-on-write"
                }
            }
            plan: {|_|
                [
                    {sh: "mkdir -p /db"}
                    {sh: "chattr +C /db"}
                ]
            }
        }
        {
            id: "storage.subvol-z"
            group: "storage"
            task: "subvolume @z at /z"
            kind: "apply"
            arch: "any"
            does: "create @z from the top-level subvolume, fstab line, mount /z"
            hint: "If /z already exists as a plain directory with data, move it by hand:\n  mkdir /tmp/z-old && mv /z/* /tmp/z-old/  (then apply, then move back)"
            check: {|_|
                let p = (sp z)
                let opts = (q [findmnt -no OPTIONS $p])
                if ($opts =~ "subvol=/@z") {
                    st "done" "subvol=@z mounted"
                } else if not ($p | path exists) {
                    st "todo" "not created"
                } else {
                    st "partial" "exists but is not a @z subvolume mount"
                }
            }
            plan: {|_|
                let p = (sp z)
                if ($p | path exists) {
                    []
                } else {
                    [
                        {
                            sh: 'top=/run/alx-top; mkdir -p "$top" && mount -o subvol=/ "$(findmnt -no SOURCE /)" "$top" && btrfs subvolume create "$top/@z" && umount "$top" && rmdir "$top"'
                        }
                        {
                            append: (sp etc fstab)
                            content: $"UUID=(q [findmnt -no UUID /]) /z btrfs noatime,compress=zstd:1,subvol=@z 0 0\n"
                            unless: "subvol=/@z"
                        }
                        {sh: "mkdir -p /z && mount /z"}
                    ]
                }
            }
        }
        {
            id: "storage.data-roots"
            group: "storage"
            task: "data roots owned by user"
            kind: "apply"
            arch: "any"
            does: "mkdir -p /n; chown -R <user>:<user> on every data root"
            hint: ""
            check: {|ctx|
                let want = $"($ctx.s.user):($ctx.s.user)"
                let bad = ($DATA_ROOTS | each {|r|
                    let p = (sp $r)
                    if not ($p | path exists) {
                        $"/($r): missing"
                    } else {
                        let own = (q [stat -c %U:%G $p])
                        if $own == $want {
                            ""
                        } else {
                            $"/($r): ($own)"
                        }
                    }
                } | where {|x| not ($x | is-empty) })
                if ($bad | is-empty) {
                    st "done" $want
                } else {
                    st "todo" ($bad | str join "  ")
                }
            }
            plan: {|ctx|
                let u = $ctx.s.user
                let dirs = ($DATA_ROOTS | where {|r|
                    (sp $r) | path exists
                })
                mut steps = []
                if not ((sp n) | path exists) {
                    $steps = ($steps ++ [
                        {sh: "mkdir -p /n"}
                        {sh: $"chown ($u):($u) /n"}
                    ])
                }
                let mounted_n = not ((q [
                    findmnt
                    -n
                    (sp n)
                ]) | is-empty)
                let rec = ($dirs | where {|r|
                    $r != "n" or not $mounted_n
                })
                if not ($rec | is-empty) {
                    let list = $rec | each {|r| $"/($r)" } | str join " "
                    $steps = ($steps ++ [
                        {sh: $"chown -R ($u):($u) ($list)"}
                    ])
                }
                if $mounted_n {
                    $steps = ($steps ++ [
                        {sh: $"chown ($u):($u) /n"}
                    ])
                }
                $steps
            }
        }
    ]
}

# ---------- tasks: boot (x86_64 + Limine/UEFI) ----------

def tasks-boot [] {
    [
        {
            id: "boot.limine"
            group: "boot"
            task: "Limine EFI on the ESP"
            kind: "apply"
            arch: "x86_64"
            does: "pacman -S limine efibootmgr; install BOOTX64.EFI"
            hint: ""
            check: {|ctx|
                if (has-pkg $ctx.pkgs limine) and (has-pkg $ctx.pkgs efibootmgr) and ((sp boot EFI BOOT BOOTX64.EFI) | path exists) {
                    st "done" "installed + on ESP"
                } else {
                    st "todo" $"limine=(has-pkg $ctx.pkgs limine) efi-bin=((sp boot EFI BOOT BOOTX64.EFI) | path exists)"
                }
            }
            plan: {|_|
                [
                    {sh: "pacman -S --needed --noconfirm limine efibootmgr"}
                    {
                        sh: "install -Dm644 /usr/share/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI"
                    }
                ]
            }
        }
        {
            id: "boot.nvram"
            group: "boot"
            task: "NVRAM entry Limine"
            kind: "apply"
            arch: "x86_64"
            does: "efibootmgr --create … --loader \\EFI\\BOOT\\BOOTX64.EFI"
            hint: "efibootmgr needs efivarfs (UEFI boot, or arch-chroot with it mounted):\n  mount -t efivarfs efivarfs /sys/firmware/efi/efivars"
            check: {|_|
                let out = (q [efibootmgr])
                if ($out | is-empty) {
                    st "partial" "efibootmgr unavailable here (chroot without efivarfs, or legacy boot)"
                } else if $out =~ "Limine" {
                    st "done" "entry present"
                } else {
                    st "todo" "no Limine entry"
                }
            }
            plan: {|_|
                let src = (q [findmnt -no SOURCE /boot])
                let disk = (q [lsblk -no PKNAME $src])
                let part = (q [lsblk -no PARTN $src])
                if ($disk | is-empty) {
                    []
                } else {
                    [
                        {
                            sh: $"efibootmgr --create --disk /dev/($disk) --part ($part) --label Limine --loader '\\EFI\\BOOT\\BOOTX64.EFI'"
                        }
                    ]
                }
            }
        }
        {
            id: "boot.limine-conf"
            group: "boot"
            task: "limine.conf (ucode first)"
            kind: "apply"
            arch: "x86_64"
            does: "write limine.conf with the root UUID and the ucode module first"
            hint: ""
            check: {|_|
                let f = (sp boot limine.conf)
                if (has-line $f "rootflags=subvol=@") and (has-line $f "boot\\(\\):/initramfs-linux\\.img") {
                    st "done" "present"
                } else {
                    st "todo" "missing or incomplete"
                }
            }
            plan: {|_|
                let uuid = (q [
                    blkid
                    -s
                    UUID
                    -o
                    value
                    (q [findmnt -no SOURCE /])
                ])
                let entry = [
                    "timeout: 1"
                    "default_entry: 1"
                    ""
                    "/Arch Linux"
                    "    protocol: linux"
                    "    path: boot():/vmlinuz-linux"
                    $"    cmdline: root=UUID=($uuid) rootflags=subvol=@ rw loglevel=3"
                    ("    module_path: boot():/" + (ucode) + ".img")
                    "    module_path: boot():/initramfs-linux.img"
                    ""
                    "/Arch Linux (fallback)"
                    "    protocol: linux"
                    "    path: boot():/vmlinuz-linux"
                    $"    cmdline: root=UUID=($uuid) rootflags=subvol=@ rw loglevel=3"
                    ("    module_path: boot():/" + (ucode) + ".img")
                    "    module_path: boot():/initramfs-linux-fallback.img"
                ]
                [
                    {
                        write: (sp boot limine.conf)
                        content: (($entry | str join "\n") + "\n")
                    }
                ]
            }
        }
        {
            id: "boot.initramfs"
            group: "boot"
            task: "initramfs + fallback"
            kind: "apply"
            arch: "x86_64"
            does: "uncomment PRESETS=('default' 'fallback'); mkinitcpio -P"
            hint: "Build failed ≠ preset problem: run mkinitcpio -p linux and read the error (MODULES wanting a package that is not installed yet)."
            check: {|_|
                let preset_fb = (
                    has-line (sp etc mkinitcpio.d linux.preset) "^PRESETS=.*fallback"
                )
                let img = sp boot initramfs-linux.img | path exists
                let fb = sp boot initramfs-linux-fallback.img | path exists
                if $img and ($fb or not $preset_fb) {
                    st "done" $"img present, fallback=($fb)"
                } else {
                    st "todo" $"img=($img) fallback=($fb) preset-asks-fallback=($preset_fb)"
                }
            }
            plan: {|_|
                [
                    {
                        sh: "sed -i \"s/^#PRESETS=('default' 'fallback')/PRESETS=('default' 'fallback')/\" /etc/mkinitcpio.d/linux.preset"
                    }
                    {sh: "mkinitcpio -P"}
                ]
            }
        }
    ]
}

# ---------- tasks: snapshots ----------

def cron-line [subvol: string, tag: string] {
    let when = if $tag == "weekly" { "0 * * 0" } else { "0 * * * *" }
    $"($when) nu /usr/local/bin/snapshot.nu ($subvol) ($tag) o+e>> /var/log/snapshot.log"
}

def cron-want [] {
    ($CRON_DAILY | each {|s| cron-line $s daily }) ++ ($CRON_WEEKLY | each {|s| cron-line $s weekly })
}

def tasks-snapshots [] {
    [
        {
            id: "snapshot.script"
            group: "snapshots"
            task: "snapshot.nu installed"
            kind: "apply"
            arch: "any"
            does: "write the one-subvolume-per-call snapshot script"
            hint: ""
            check: {|_|
                let now = (read-file (sp usr local bin snapshot.nu))
                if ($now | is-empty) {
                    st "todo" "missing"
                } else if $now == ($SNAPSHOT_NU | str substring 1.. | str trim) {
                    st "done" "matches"
                } else {
                    st "partial" "differs from the bundled version"
                }
            }
            plan: {|_|
                [
                    {
                        write: (sp usr local bin snapshot.nu)
                        content: ($SNAPSHOT_NU | str substring 1..)
                    }
                    {sh: "chmod +x /usr/local/bin/snapshot.nu"}
                ]
            }
        }
        {
            id: "snapshot.cron"
            group: "snapshots"
            task: "cronie + crontab (7d 2w)"
            kind: "apply"
            arch: "any"
            does: "pacman -S cronie; systemctl enable cronie; merge the snapshot lines into root's crontab"
            hint: "Pause: touch /run/snapshot-pause (all) or /run/snapshot-pause-@m (one subvol)."
            check: {|ctx|
                let en = (q [systemctl is-enabled cronie])
                let cur = q [crontab -l] | lines | each {|l| $l | str trim }
                let miss = (cron-want | where {|w|
                    not ($cur | any {|c| $c == $w })
                })
                if (has-pkg $ctx.pkgs cronie) and $en == "enabled" and ($miss | is-empty) {
                    st "done" $"((cron-want) | length) lines"
                } else {
                    st "partial" $"installed=(has-pkg $ctx.pkgs cronie) enabled=($en) missing=($miss | length)"
                }
            }
            plan: {|_|
                let cur = (
                    q [crontab -l]
                    | lines
                    | each {|l| $l | str trim }
                    | where {|l| not ($l | is-empty) }
                )
                let miss = (cron-want | where {|w|
                    not ($cur | any {|c| $c == $w })
                })
                mut lines = $cur
                if not ($cur | any {|c| $c =~ "^CRON_TZ=" }) {
                    $lines = ($CRON_HEAD | lines) ++ $lines
                }
                $lines = ($lines ++ $miss)
                [
                    {sh: "pacman -S --needed --noconfirm cronie"}
                    {
                        write: "/tmp/alx/crontab"
                        content: (($lines | str join "\n") + "\n")
                    }
                    {sh: "crontab /tmp/alx/crontab"}
                    {sh: "systemctl enable --now cronie"}
                ]
            }
        }
    ]
}

# ---------- tasks: mirrors ----------

def tasks-mirrors [] {
    [
        {
            id: "mirrors.reflector"
            group: "mirrors"
            task: "Indonesian mirrors"
            kind: "apply"
            arch: "x86_64"
            does: "reflector --country Indonesia --latest 10"
            hint: "ALARM keeps its own mirrorlist — edit /etc/pacman.d/mirrorlist by hand there."
            check: {|ctx|
                let n = (file-lines (sp etc pacman.d mirrorlist) | where {|l|
                    $l =~ "^Server = "
                } | length)
                if (has-pkg $ctx.pkgs reflector) and $n > 0 {
                    st "done" $"($n) servers"
                } else {
                    st "todo" $"reflector=(has-pkg $ctx.pkgs reflector) servers=($n)"
                }
            }
            plan: {|_|
                [
                    {sh: "pacman -S --needed --noconfirm reflector"}
                    {
                        sh: "reflector --country Indonesia --latest 10 --save /etc/pacman.d/mirrorlist"
                    }
                ]
            }
        }
    ]
}

# ---------- tasks: mdrv ----------

def user-home [user: string] {

    # getent prints 7 colon-separated fields; home is the 6th
    let raw = (q [getent passwd $user])
    let fields = $raw | split row ":"
    if ($fields | length) > 5 {
        $fields.5
    } else {
        ""
    }
}

def tasks-mdrv [] {
    [
        {
            id: "mdrv.repo"
            group: "mdrv"
            task: "[mdrv] pacman repo"
            kind: "apply"
            arch: "any"
            does: "append the [mdrv] block to pacman.conf, then pacman -Syu"
            hint: ""
            check: {|_|
                let conf = (sp etc pacman.conf)
                let has = (has-line $conf "^\\[mdrv\\]")
                let srv = (has-line $conf "mdrv\\.github\\.io/alarm")
                if $has and $srv {
                    st "done" "configured"
                } else {
                    st "todo" $"block=($has) server=($srv)"
                }
            }
            plan: {|ctx|
                [
                    {
                        append: (sp etc pacman.conf)
                        content: $"[mdrv]\nSigLevel = Optional TrustAll\nServer = ($MDRV_SERVER)/($ctx.arch)\n\n"
                        unless: "^\\[mdrv\\]"
                    }
                    {sh: "pacman -Syu --noconfirm"}
                ]
            }
        }
        {
            id: "mdrv.paru"
            group: "mdrv"
            task: "paru (AUR helper)"
            kind: "apply"
            arch: "x86_64"
            does: "build paru-bin from the AUR as the user, pacman -U as root"
            hint: "On aarch64 build paru from source by hand (rust toolchain) or skip it."
            check: {|_|
                if (q [paru --version] | is-empty) {
                    st "todo" "not installed"
                } else {
                    st "done" (q [paru --version] | lines | first)
                }
            }
            plan: {|ctx|
                let u = $ctx.s.user
                [
                    {sh: "pacman -S --needed --noconfirm base-devel git"}
                    {
                        as: $u
                        sh: "rm -rf /tmp/paru-bin && git clone --depth=1 https://aur.archlinux.org/paru-bin.git /tmp/paru-bin && cd /tmp/paru-bin && makepkg -f --noconfirm"
                    }
                    {
                        sh: "pacman -U --noconfirm /tmp/paru-bin/paru-bin-*.pkg.tar.zst"
                    }
                ]
            }
        }
        {
            id: "mdrv.u27"
            group: "mdrv"
            task: "u27 dotfiles + ~/.u.nuon"
            kind: "apply"
            arch: "any"
            does: "just curl prek; unpack the u27-dist tarball into /g; just bootstrap as the user"
            hint: "just bootstrap runs prek install + nu scripts/u27.nu bootstrap (writes the ~/.u.nuon skeleton when missing, then applies every link)."
            check: {|ctx|
                let repo = sp g u27 apps.nuon | path exists
                let home = (user-home $ctx.s.user)
                let manifest = (not ($home | is-empty)) and (($home | path join .u.nuon) | path exists)
                if $repo and $manifest {
                    st "done" $"/g/u27 + ($home)/.u.nuon"
                } else if $repo {
                    st "partial" "u27 unpacked, ~/.u.nuon missing (just bootstrap creates it)"
                } else {
                    st "todo" "/g/u27 missing"
                }
            }
            plan: {|ctx|
                let u = $ctx.s.user
                mut steps = [
                    {sh: "pacman -S --needed --noconfirm just curl prek git"}
                    {sh: $"install -d -o ($u) -g ($u) /g"}
                ]
                if not ((sp g u27 apps.nuon) | path exists) {
                    $steps = ($steps ++ [
                        {as: $u, sh: ("mkdir -p /g/u27 && curl -fsSL " + $U27_DIST + " | tar xz -C /g")}
                    ])
                }
                $steps = ($steps ++ [
                    {as: $u, sh: "cd /g/u27 && just bootstrap"}
                ])
                $steps
            }
        }
    ]
}

# ---------- the registry ----------

def tasks [] {
    (
        (tasks-base) ++ (tasks-storage) ++ (tasks-boot) ++ (tasks-snapshots) ++ (tasks-mirrors) ++ (tasks-mdrv)
    )
    | where {|t| $t.arch == "any" or $t.arch == (arch) }
}

# ---------- settings ----------

def or-default [v: string, d: string] {
    let t = $v | str trim
    if ($t | is-empty) { $d } else { $t }
}

def default-settings [] {
    let host = (or-default (read-file (sp etc hostname)) "archlinux")
    let user = or-default ($env.SUDO_USER? | default "") "ua"
    {
        hostname: (or-default ($env.ALX_HOSTNAME? | default "") $host)
        swap: (int-or ($env.ALX_SWAP? | default "") 8)
        user: (or-default ($env.ALX_USER? | default "") $user)
    }
}

# settings as the TUI hands them back: three textbox strings
def settings-from [
    host: string
    swap: string
    user: string
    fallback: record
] {
    let h = (or-default $host $fallback.hostname)
    let u = (or-default $user $fallback.user)
    let n = (int-or $swap $fallback.swap)
    {
        hostname: (
            if ($h =~ "^[A-Za-z0-9][A-Za-z0-9.-]*$") { $h } else { $fallback.hostname }
        )
        swap: (if $n > 0 and $n < 512 { $n } else { $fallback.swap })
        user: (if ($u =~ "^[a-z_][a-z0-9_-]*$") { $u } else { $fallback.user })
    }
}

def settings-from-state [state: record] {
    (settings-from
        ($state.values.host? | default "")
        ($state.values.swap? | default "")
        ($state.values.user? | default "")
        (default-settings)
    )
}

# ---------- rows ----------

def status-cell [r: record] {
    if $r.running {
        "» run"
    } else {
        match $r.state {
            done => "✓ done"
            partial => "◐ part"
            _ => "✗ todo"
        }
    }
}

def check-all [s: record] {
    let ctx = (make-ctx $s)
    tasks | each {|t|
        let r = (try {
            do $t.check $ctx
        } catch {|e|
            st "partial" $"check failed: ($e.msg | str substring 0..60)"
        })
        let row = {
            id: $t.id
            group: $t.group
            task: $t.task
            kind: $t.kind
            does: $t.does
            hint: $t.hint
            state: $r.status
            detail: $r.detail
            running: (is-running $t.id)
            last: (read-file (done-file $t.id))
        }
        $row | insert status (status-cell $row)
    }
}

def find-task [id: string] {
    tasks | where {|t| $t.id == $id } | get 0?
}

# ---------- plan: describe + execute ----------

def describe-step [step: record] {
    if not ($step.as? | is-empty) {
        $"  as ($step.as): ($step.sh)"
    } else if not ($step.sh? | is-empty) {
        $"  $ ($step.sh)"
    } else if not ($step.write? | is-empty) {
        let n = $step.content | lines | length
        $"  write ($step.write) — ($n) lines"
    } else {
        $"  append ($step.append) unless /($step.unless)/"
    }
}

def plan-lines [t: record, s: record] {
    let steps = (do $t.plan (make-ctx $s))
    if ($steps | is-empty) {
        ["  (nothing to do — already as intended)"]
    } else {
        $steps | each {|step| describe-step $step }
    }
}

def task-info [row: record] {
    let t = (find-task $row.id)
    mut out = [
        $"($row.task)"
        $"kind: ($row.kind)   state: ($row.state)   ($row.detail)"
        ""
        $"apply does: ($row.does)"
    ]
    if not ($row.hint | is-empty) {
        let hand = $row.hint | lines | each {|l| $"  ($l)" }
        $out = ($out ++ ["" "by hand:"] ++ $hand)
    }
    if $row.kind == "apply" and $row.state != "done" and not ($t | is-empty) {
        $out = ($out ++ ["" "plan:"] ++ (plan-lines $t (default-settings)))
    }
    if not ($row.last | is-empty) {
        $out = ($out ++ ["" $"last run: exit ($row.last)"])
    }
    $out | str join "\n"
}

def log-lines [id: string] {
    file-lines (log-file $id)
}

def exec-plan [t: record, s: record] {

    # one step failing stops the plan; the exit code lands in <id>.done
    let ctx = (make-ctx $s)
    mut code = 0
    for step in (do $t.plan $ctx) {
        let r = if not ($step.as? | is-empty) {
            print $"as ($step.as): ($step.sh)"
            (^sudo -H -u $step.as sh -c $step.sh | complete)
        } else if not ($step.sh? | is-empty) {
            print $"$ ($step.sh)"
            (^sh -c $step.sh | complete)
        } else if not ($step.write? | is-empty) {
            print $"write ($step.write)"
            mkdir ($step.write | path dirname)
            $step.content | save -f $step.write
            {exit_code: 0, stdout: "", stderr: ""}
        } else {
            print $"append ($step.append)"
            let cur = (
                if ($step.append | path exists) { open --raw $step.append } else { "" }
            )
            ($cur + $step.content) | save -f $step.append
            {exit_code: 0, stdout: "", stderr: ""}
        }
        if ($r.stdout | str trim | is-empty) == false {
            print $r.stdout
        }
        if ($r.stderr | str trim | is-empty) == false {
            print $r.stderr
        }
        if $r.exit_code != 0 {
            $code = $r.exit_code
            print $"FAILED (exit ($code)) at: ($step.sh? | default $step.write?)"
            break
        }
    }
    $code
}

# ---------- TUI ----------

def is-rows [v] {
    ($v | describe) =~ "^(table|list)"
}

def summary [rows: list<any>] {
    let total = $rows | length
    let done = $rows | where state == "done" | length
    let run = $rows | where running == true | length
    let tail = if $run > 0 { $" · ($run) running" } else { "" }
    $"($done)/($total) done · ($total - $done) left($tail)   enter: run · space: pick · r: recheck · /: filter · q: quit"
}

def build [rows: list<any>, s: record] {
    $rows
    | tui split --vertical --sizes [3 1fr] [
        (tui split --sizes [1fr 1fr 1fr] [
            (tui textbox --id host --title "hostname" --value $s.hostname)
            (tui textbox --id swap --title "swap GiB" --value ($s.swap | into string))
            (tui textbox --id user --title "user" --value $s.user)
        ])
        (tui split --sizes [66 1fr] [
            (tui table --id tasks --title "tasks" --multi --columns [status task detail])
            (tui split --vertical --sizes [1fr 12] [
                (tui preview --id info --title "task" --from tasks {|row| task-info $row })
                (tui log --id outlog --title "output" --max-lines 500 --from tasks {|row| log-lines $row.id })
            ])
        ])
    ]
    | tui search --id q --bind / --title "filter"
    | tui label --id foot --status (summary $rows)
    | tui bind enter {|state|
        # the table's checked rows (multi), else the highlighted one
        let checked = $state.values.tasks?.checked? | default []
        if ($checked | is-empty) {
            let one = $state.values.tasks?.row? | default []
            if ($one | is-empty) or ($one | describe | str starts-with "table") {
                null
            } else {
                {action: submit, selected: [$one]}
            }
        } else {
            {action: submit, selected: $checked}
        }
    }
    | tui bind r {|state|
        rows-for (settings-from-state $state)
    }
}

def rows-for [s: record] {
    check-all $s
}

def confirm-tui [picked: list<any>, s: record] {
    let items = $picked | each {|r| {id: $r.id, label: $r.task} }
    $items
    | tui split --sizes [42 1fr] [
        (tui select --id pick --display label --title "run these?")
        (tui preview --id plan --title "plan" {|row|
            let t = (find-task $row.id)
            ([$"($row.label)"] ++ [""] ++ (plan-lines $t $s)) | str join "\n"
        })
    ]
    | tui label --status "enter: run all listed · esc/q: cancel"
    | tui run --dialog --size [100 30]
}

def launch [id: string, s: record] {
    mkdir (log-dir)
    rm --force (log-file $id) (done-file $id)
    let cmd = (
        "setsid nu '" + $SELF + "' --run '" + $id + "' --hostname '" + $s.hostname + "' --swap " + ($s.swap | into string) + " --user '" + $s.user + "' > '" + (log-file $id) + "' 2>&1 < /dev/null &"
    )
    ^sh -c $cmd | ignore
}

def tui-main [] {
    mut s = (default-settings)
    mut rows = (rows-for $s)
    loop {
        let r = (build $rows $s | tui run --refresh 1sec {|state|
            if (any-running) {
                rows-for (settings-from-state $state)
            } else {
                null
            }
        })
        if $r.action != "submit" {
            break
        }
        # a textbox's Enter hands back its text: adopt the settings and reopen
        if not (is-rows $r.selected) {
            let host = $r.values.host? | default ""
            let swap = $r.values.swap? | default ""
            let user = $r.values.user? | default ""
            $s = (settings-from $host $swap $user $s)
            $rows = (rows-for $s)
            continue
        }
        let picked = $r.selected | where {|x| not ($x.id? | is-empty) }
        $s = (
            (settings-from
                ($r.values.host? | default "")
                ($r.values.swap? | default "")
                ($r.values.user? | default "")
                $s
            )
        )
        if ($picked | is-empty) {
            $rows = (rows-for $s)
            continue
        }
        let c = (confirm-tui $picked $s)
        if $c.action == "submit" and not ($c.selected | is-empty) {
            for p in $picked {
                launch $p.id $s
            }
        }
        $rows = (rows-for $s)
    }
}

def main [
    --check,              # one-shot status table, no TUI
    --plan: string = "",  # print what apply would do for one task id
    --run: string = "",   # internal: execute one task's plan (the TUI spawns this detached)
    --hostname: string = "",
    --swap: int = -1,
    --user: string = ""
] {
    let base = (default-settings)
    let s = (
        settings-from (if $hostname == "" { $base.hostname } else { $hostname }) (
            if $swap < 0 {
                ""
            } else {
                $swap | into string
            }
        ) (if $user == "" { $base.user } else { $user }) $base
    )
    if $plan != "" {
        let t = (find-task $plan)
        if ($t | is-empty) {
            print $"unknown task '($plan)' — ids: ((tasks | get id | str join ', '))"
            exit 1
        }
        print $"($t.id) — ($t.task)"
        print $"does: ($t.does)"
        plan-lines $t $s | each {|l| print $l }
        return
    }
    if $run != "" {
        let t = (find-task $run)
        if ($t | is-empty) {
            print $"unknown task '($run)'"
            exit 1
        }
        mkdir (log-dir)
        print $"== ($t.id): ($t.task)  [$((date now) | format date '%H:%M:%S')]"
        let code = (exec-plan $t $s)
        print $"== done, exit ($code)"
        $code | into string | save -f (done-file $run)
        exit $code
    }
    if $check {
        # printed explicitly: a bare `return` swallows whatever the last pipeline produced
        rows-for $s | select status group task detail | table --index=false | print
    } else {
        if (root | is-empty) and ((int-or (q [id -u]) 1) != 0) {
            print "alx needs root:  sudo nu alx.nu   (or --check for a read-only look)"
            exit 1
        }
        try {
            tui-main
        } catch {|e|
            print $"the TUI needs a real terminal (or use --check): ($e.msg)"
            exit 1
        }
    }
}
