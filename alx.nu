#!/usr/bin/env nu
# alx.nu — Arch Linux install + post-install checklist (mdrv), Nushell TUI edition.
#
# One tool for BOTH phases. From the Arch ISO (detected via /run/archiso, an
# overlay root, or archiso boot params) it drives the whole install: preflight
# gates, partitioning, mkfs, subvolumes, mounts, swap, pacstrap, fstab, chroot
# config and Limine — every task with a real `check`, so an interrupted run
# resumes where it stopped. On the installed system it is the post-install
# checklist it always was; the same task definitions serve both stages.
#
#   nu alx.nu                  the TUI (as root: sudo nu alx.nu)
#   nu alx.nu --check          one-shot status table, no TUI
#   nu alx.nu --plan id        print what `apply` would do for one task
#   nu alx.nu --run id         internal: execute one task's plan (detached)
#   nu alx.nu --run-seq a,b,c  internal: run tasks in order, stop on first failure
#
# Task kinds: `apply` (check + plan) and `manual` (check only — the preview
# tells you what to do by hand). Settings (hostname, swap size, user, and on
# the ISO the disk to wipe) are textbox widgets in the TUI and travel with
# every plan. From the ISO, target paths resolve under /mnt and target
# commands run through arch-chroot.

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

# the current rows, shared with TUI binds — closures passed to the tui
# plugin lose captured locals, so binds read this file instead
def rows-cache [] {
    "/tmp/alx/rows.nuon"
}

# the make-ctx result, shared with preview closures — a scroll step
# re-renders the preview, and rebuilding the ctx there spawns a full
# pacman -Qq per cursor move (the CPU spike). Best-effort cache: stale
# or missing just falls back to building a fresh ctx.
def ctx-cache [] {
    "/tmp/alx/ctx.nuon"
}

def ctx-cached [] {
    try {
        open (ctx-cache)
    } catch {
        make-ctx (default-settings)
    }
}

def rows-cache-write [rows: list<any>] {
    try {
        mkdir (log-dir)
        $rows | to nuon | save -f (rows-cache)
    } catch { null }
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

# a killed queue leaves its per-task logs behind (no .done), which makes
# the file-based is-running report "running" forever — and the old
# refresh hook then re-ran a full check-all every second, indefinitely
def queue-alive [] {
    not (q [pgrep -f "alx.nu --run-seq"] | is-empty)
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
        pkgs: (pkg-list)
    }
}

# ---------- stage: ISO vs installed system ----------

# raw markers for the stage decision — a record so tests can fake them
def stage-markers [] {
    {
        run_archiso: ("/run/archiso" | path exists)
        fstype: (q [findmnt -no FSTYPE /])
        cmdline: (read-file "/proc/cmdline")
    }
}

# "iso" when any strong live-medium marker hits, "booted" otherwise
def detect-stage [m: record] {
    # ALX_STAGE=iso|booted overrides detection — fixtures and tests on
    # hosts whose root fs is an overlay (containers) would read as ISO
    let o = $env.ALX_STAGE? | default ""
    if $o == "iso" or $o == "booted" {
        $o
    } else {
        let iso = $m.run_archiso or ($m.fstype == "overlay") or ($m.cmdline =~ "archisolabel=|archisosearchuuid=")
        if $iso { "iso" } else { "booted" }
    }
}

def stage [] {
    detect-stage (stage-markers)
}

def in-iso [] {
    (stage) == "iso"
}

# target paths resolve under /mnt when running from the ISO
def tgt [...parts: string] {
    if (in-iso) {
        "/mnt" | path join ...$parts
    } else {
        sp ...$parts
    }
}

# package list of the TARGET — through --sysroot from the ISO
def pkg-list [] {
    if (in-iso) {
        q [pacman --sysroot /mnt -Qq] | lines
    } else {
        q [pacman -Qq] | lines
    }
}

# ---------- small pure helpers (unit-tested in scripts/test.nu) ----------

# partition node: nvme/mmcblk/md take pN, plain disks take N
def part-path [disk: string, n: int] {
    let d = $disk | str replace --regex "^/dev/" ""
    if $d =~ "(nvme|mmcblk|md)" {
        $"/dev/($d)p($n)"
    } else {
        $"/dev/($d)($n)"
    }
}

# linux-firmware vendor-id -> subpackages (the §6a table, single source)
def fw-map [ids: list<string>] {
    mut got = []
    for id in $ids {
        let v = $id | str substring 0..<4
        let add = match $v {
            "1002" => [linux-firmware-amdgpu linux-firmware-amd]
            "10de" => [linux-firmware-nvidia]
            "8086" => [linux-firmware-intel]
            "14c3" => [linux-firmware-mediatek]
            "168c" => [linux-firmware-atheros]
            "10ec" => [linux-firmware-realtek]
            "14e4" => [linux-firmware-broadcom]
            _ => []
        }
        $got = ($got ++ $add)
    }
    $got | uniq
}

# vendor-ids of present hardware (PCI vga/3d/net/audio + USB devices)
def fw-ids [] {
    let pci = (q [lspci -nn] | lines | where {|l|
        $l =~ "VGA|3D controller|Network controller|Ethernet controller|Audio device"
    })
    let usb = q [lsusb] | lines
    ($pci ++ $usb)
    | each {|l|
        $l | parse -r '\[(?P<id>[0-9a-f]{4}):[0-9a-f]{4}\]' | get 0?.id? | default ""
    }
    | where {|x| not ($x | is-empty) }
}

# seconds the local clock is BEHIND an HTTP Date header (negative = ahead)
def date-skew [local_s: int, http_date: string] {
    # GNU date does both conversions — nushell 0.117 datetime→epoch is unreliable
    let remote_s = q [date -d $http_date "+%s"] | into int
    $local_s - $remote_s
}

# local clock vs a mirror's Date header, in seconds; null = no network
def clock-skew [] {
    let local = q [date "+%s"] | into int
    let hdr = (q [curl -fsSI --max-time 8 https://mdrv.github.io] | lines | where {|l|
        $l =~ "(?i)^date:"
    } | get 0? | default "")
    if ($hdr | is-empty) {
        null
    } else {
        date-skew $local ($hdr | str replace --regex "(?i)^date:\\s*" "")
    }
}

# is a shadow entry password-SET? (a hash is present and not ! or *)
def pw-set [shadow_path: string, name: string] {
    let line = (
        file-lines $shadow_path
        | where {|l| $l =~ $"^($name):" }
        | get 0?
        | default ""
    )
    if ($line | is-empty) {
        false
    } else {
        let h = $line | split row ":" | get 1? | default ""
        (($h | str length) > 2) and (not ($h =~ "^[!*]"))
    }
}

# groups a user belongs to, parsed from passwd+group (works against any root)
def user-groups [passwd_path: string, group_path: string, user: string] {
    let pl = (
        file-lines $passwd_path
        | where {|l| $l =~ $"^($user):" }
        | get 0?
        | default ""
    )
    if ($pl | is-empty) {
        []
    } else {
        let gid = $pl | split row ":" | get 3? | default ""
        file-lines $group_path
        | where {|g|
            let f = $g | split row ":"
            (($f | length) > 3) and (($f.2 == $gid) or (($f.3 | split row ",") | any {|m| $m == $user }))
        }
        | each {|g| $g | split row ":" | get 0 }
    }
}

# passwords travel in this 0600 tmpfs file (user:pass lines for chpasswd)
def pass-file [] {
    "/run/alx/passwd.txt"
}

# dry-run bookkeeping: append the would-be command to ALX_DRY_LOG
def record-dry [log: string, line: string] {
    if not ($log | is-empty) {
        ($line + "\n") | save --append --raw $log
    }
    {exit_code: 0, stdout: "", stderr: ""}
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
            task: "hostname"
            kind: "apply"
            arch: "any"
            does: "write /etc/hostname (/etc/hosts ships with the filesystem package)"
            hint: ""
            check: {|ctx|
                let now = (read-file (tgt etc hostname))
                if $now == $ctx.s.hostname {
                    st "done" $ctx.s.hostname
                } else {
                    st "todo" $"is '($now)' — want '($ctx.s.hostname)'"
                }
            }
            plan: {|ctx|
                [
                    {
                        write: (tgt etc hostname)
                        content: $"($ctx.s.hostname)\n"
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
                    (tgt etc localtime)
                ])
                if $now == "/usr/share/zoneinfo/Asia/Jakarta" {
                    st "done" "Asia/Jakarta"
                } else {
                    st "todo" $now
                }
            }
            plan: {|_|
                let tz = (pref (prefs-load) "timezone" "Asia/Jakarta")
                [
                    {
                        sh: $"ln -sf /usr/share/zoneinfo/($tz) (tgt etc localtime)"
                    }
                    {ch: "hwclock --systohc"}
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
                let gen = (tgt etc locale.gen)
                let en = (has-line $gen "^en_US.UTF-8 UTF-8")
                let ja = (has-line $gen "^ja_JP.UTF-8 UTF-8")
                let extra = (pref (prefs-load) "extra-locales" [])
                let missing = $extra | where {|l| not (has-line $gen $"^($l)") } | length
                let conf = (read-file (tgt etc locale.conf))
                if $en and $ja and $missing == 0 and ($conf =~ "LANG=en_US.UTF-8") {
                    st "done" $"en_US.UTF-8 + ja_JP.UTF-8 + ($extra | length) extra"
                } else {
                    st "todo" $"en=($en) ja=($ja) missing-extra=($missing) locale.conf='($conf)'"
                }
            }
            plan: {|_|
                mut steps: list<any> = [
                    {
                        append: (tgt etc locale.gen)
                        content: "en_US.UTF-8 UTF-8\n"
                        unless: "^en_US.UTF-8 UTF-8"
                    }
                    {
                        append: (tgt etc locale.gen)
                        content: "ja_JP.UTF-8 UTF-8\n"
                        unless: "^ja_JP.UTF-8 UTF-8"
                    }
                ]
                let extra = (pref (prefs-load) "extra-locales" [])
                for loc in $extra {
                    $steps = ($steps ++ [
                        {
                            append: (tgt etc locale.gen)
                            content: $"($loc)\n"
                            unless: $"^($loc)"
                        }
                    ])
                }
                $steps = ($steps
                    | append {
                        write: (tgt etc locale.conf)
                        content: "LANG=en_US.UTF-8\n"
                    }
                    | append {ch: "locale-gen"})
                $steps
            }
        }
        {
            id: "base.vconsole"
            group: "base"
            task: "vconsole keymap"
            kind: "apply"
            arch: "any"
            does: "write /etc/vconsole.conf — KEYMAP from prefs (edit in the task details form, default us)"
            hint: ""
            check: {|_|
                let km = (pref (prefs-load) "keymap" "us")
                if (has-line (tgt etc vconsole.conf) $"^KEYMAP=($km)") {
                    st "done" $km
                } else {
                    st "todo" $"want ($km)"
                }
            }
            plan: {|_|
                let km = (pref (prefs-load) "keymap" "us")
                [
                    {
                        write: (tgt etc vconsole.conf)
                        content: $"KEYMAP=($km)\n"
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
                let groups = ((user-groups
                    (tgt etc passwd)
                    (tgt etc group)
                    $ctx.s.user
                ))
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
                let groups = (user-groups (tgt etc passwd) (tgt etc group) $u)
                if ($groups | is-empty) {
                    [
                        {
                            ch: $"useradd -m -G wheel,realtime,uucp,systemd-journal ($u)"
                        }
                    ]
                } else {
                    let miss = (missing-pkgs $groups [wheel realtime uucp systemd-journal])
                    if ($miss | is-empty) {
                        []
                    } else {
                        [
                            {ch: $"usermod -aG ($miss | str join ',') ($u)"}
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
                if (in-iso) {
                    st "partial" "ISO stage: iso.passwd handles this"
                } else {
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
            }
            plan: {|_| [] }
        }
        {
            id: "base.sudoers"
            group: "base"
            task: "sudoers: %wheel"
            kind: "apply"
            arch: "any"
            does: "uncomment %wheel NOPASSWD (or plain %wheel), visudo -c"
            hint: ""
            check: {|_|
                let f = (tgt etc sudoers)
                let plain = (has-line $f '^%wheel ALL=\(ALL:ALL\) ALL$')
                let nopw = (has-line $f '^%wheel ALL=\(ALL:ALL\) NOPASSWD: ALL$')
                if $nopw {
                    st "done" "wheel NOPASSWD"
                } else if $plain {
                    st "done" "enabled — password required"
                } else {
                    st "todo" "commented out"
                }
            }
            plan: {|_|
                let mode = (pref (prefs-load) "sudoers-mode" "nopasswd")
                let sed = (if $mode == "password" {
                    "s/^# %wheel ALL=\\(ALL:ALL\\) ALL/%wheel ALL=\\(ALL:ALL\\) ALL/"
                } else {
                    "s/^# %wheel ALL=\\(ALL:ALL\\) NOPASSWD: ALL/%wheel ALL=\\(ALL:ALL\\) NOPASSWD: ALL/"
                })
                [
                    {sh: $"sed -i '($sed)' (tgt etc sudoers)"}
                    {ch: "visudo -c"}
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
                let want = (
                    (tgt
                        etc
                        systemd
                        system
                        multi-user.target.wants
                        NetworkManager.service
                    )
                )
                if (has-pkg $ctx.pkgs networkmanager) and ($want | path exists) {
                    st "done" "enabled"
                } else {
                    st "todo" $"enabled=(($want | path exists))"
                }
            }
            plan: {|_|
                [
                    {ch: "pacman -S --needed --noconfirm networkmanager"}
                    {ch: "systemctl enable NetworkManager"}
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
            does: "pacman -S --needed base linux linux-headers btrfs-progs sudo vim neovim nushell git fzf ripgrep yazi fastfetch unison openssh autossh realtime-privileges wireless-regdb networkmanager <ucode>"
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
                        sh: $"pacman -S --needed --noconfirm ((missing-pkgs $ctx.pkgs (pkgs-want)) | str join ' ')"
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
        base-devel
        curl
        linux
        linux-headers
        btrfs-progs
        sudo
        vim
        neovim
        nushell
        git
        fzf
        ripgrep
        yazi
        fastfetch
        unison
        openssh
        autossh
        realtime-privileges
        wireless-regdb
        networkmanager
        (ucode)
    ]
    | where {|p| not ($p | is-empty) }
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
            does: "btrfs mkswapfile NOCOW, chmod 600, swapon, fstab line"
            hint: ""
            check: {|ctx|
                let p = (tgt swap swapfile)
                let size = (int-or (q [stat -c %s $p]) 0)
                let want = (want-gib $ctx.s.swap)
                let nocow = ((q [lsattr -d $p]) =~ "C")
                let active = ((q [swapon --show=NAME --noheadings] | lines | any {|l|
                    $l =~ "swapfile"
                }))
                let fs = (has-line (tgt etc fstab) "^/swap/swapfile\\s")
                let gib = $size / 1073741824 | into int
                if $size == $want and $nocow and $active and $fs {
                    st "done" $"($gib) GiB, NOCOW, active"
                } else {
                    st "partial" $"size=($gib)G want=($ctx.s.swap)G nocow=($nocow) active=($active) fstab=($fs)"
                }
            }
            plan: {|ctx|
                let p = (tgt swap swapfile)
                [
                    {sh: $"swapoff ($p) || true"}
                    {sh: $"rm -f ($p)"}
                    {
                        sh: $"btrfs filesystem mkswapfile --size ($ctx.s.swap)G ($p)"
                    }
                    {sh: $"chmod 600 ($p)"}
                    {sh: $"swapon ($p)"}
                    {
                        append: (tgt etc fstab)
                        content: "/swap/swapfile none swap defaults 0 0\n"
                        unless: "^/swap/swapfile\\s"
                    }
                ]
            }
        }
        {
            id: "storage.fstab"
            group: "storage"
            task: "fstab filled (12 subvols)"
            kind: "manual"
            arch: "any"
            does: ""
            hint: "By hand, it is the one file worth reading before reboot. From the ISO side alx writes it (iso.fstab). By hand:\n  genfstab -U /mnt > /mnt/etc/fstab   (overwrite — >> duplicates)\n  echo '/swap/swapfile none swap defaults 0 0' >> /mnt/etc/fstab\nThen add the @z line (UUID from blkid):\n  UUID=<uuid> /z btrfs noatime,compress=zstd:1,subvol=@z 0 0\nAnd, when the external SSD is permanent, its bind mount under /n."
            check: {|_|
                let why = (fstab-gaps)
                if ($why | is-empty) {
                    st "done" "12 subvols + ESP + swapfile"
                } else {
                    st "partial" $"missing: ($why | str join ', ')"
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
                let lines = (file-lines (tgt etc fstab) | where {|l|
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
                if not ((tgt db) | path exists) {
                    st "todo" "/db missing"
                } else if (q [
                    lsattr
                    -d
                    (tgt db)
                ]) =~ "C" {
                    st "done" "NOCOW"
                } else {
                    st "todo" "copy-on-write"
                }
            }
            plan: {|_|
                [
                    {ch: "mkdir -p /db"}
                    {ch: "chattr +C /db"}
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
                let p = (tgt z)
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
                let p = (tgt z)
                if ($p | path exists) {
                    []
                } else {
                    let rootsrc = (
                        if (in-iso) {
                            q [findmnt -no SOURCE /mnt]
                        } else {
                            q [findmnt -no SOURCE /]
                        }
                    )
                    let fsuuid = (
                        if (in-iso) {
                            q [findmnt -no UUID /mnt]
                        } else {
                            q [findmnt -no UUID /]
                        }
                    )
                    [
                        {
                            ch: (
                                'top=/run/alx-top; mkdir -p "$top" && mount -o subvol=/ "' + $rootsrc + '" "$top" && btrfs subvolume create "$top/@z" && umount "$top" && rmdir "$top"'
                            )
                        }
                        {
                            append: (tgt etc fstab)
                            content: $"UUID=($fsuuid) /z btrfs noatime,compress=zstd:1,subvol=@z 0 0\n"
                            unless: "subvol=/@z"
                        }
                        {ch: "mkdir -p /z && mount /z"}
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
                    let p = (tgt $r)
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
                    (tgt $r) | path exists
                })
                mut steps = []
                if not ((tgt n) | path exists) {
                    $steps = ($steps ++ [
                        {ch: "mkdir -p /n"}
                        {ch: $"chown ($u):($u) /n"}
                    ])
                }
                let mounted_n = not ((q [
                    findmnt
                    -n
                    (tgt n)
                ]) | is-empty)
                let rec = ($dirs | where {|r|
                    $r != "n" or not $mounted_n
                })
                if not ($rec | is-empty) {
                    let list = $rec | each {|r| $"/($r)" } | str join " "
                    $steps = ($steps ++ [
                        {ch: $"chown -R ($u):($u) ($list)"}
                    ])
                }
                if $mounted_n {
                    $steps = ($steps ++ [
                        {ch: $"chown ($u):($u) /n"}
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
                let hook = (tgt etc pacman.d hooks 99-limine-esp.hook)
                if (has-pkg $ctx.pkgs limine) and (has-pkg $ctx.pkgs efibootmgr) and ((tgt boot EFI BOOT BOOTX64.EFI) | path exists) and ($hook | path exists) {
                    st "done" "installed + on ESP"
                } else {
                    st "todo" $"limine=(has-pkg $ctx.pkgs limine) efi-bin=((tgt boot EFI BOOT BOOTX64.EFI) | path exists) hook=(($hook | is-empty) or (not ($hook | path exists)))"
                }
            }
            plan: {|_|
                [
                    {ch: "pacman -S --needed --noconfirm limine efibootmgr"}
                    {
                        write: ((tgt
                            etc
                            pacman.d
                            hooks
                            99-limine-esp.hook
                        ))
                        content: "[Trigger]\nOperation = Install\nOperation = Upgrade\nType = Path\nTarget = usr/share/limine/BOOTX64.EFI\n\n[Action]\nDescription = Sync Limine binary to the ESP\nWhen = PostTransaction\nExec = /usr/bin/install -Dm644 /usr/share/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI\n"
                    }
                    {
                        ch: "install -Dm644 /usr/share/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI"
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
                    st "partial" "efibootmgr unavailable here (no efivarfs, VM, or legacy boot)"
                } else {
                    let num = (
                        $out
                        | lines
                        | where {|l| $l =~ "Boot.* Limine" }
                        | get 0?
                        | default ""
                        | str replace --regex "^Boot(\\w+).*" "$1"
                    )
                    let order = (
                        $out
                        | lines
                        | where {|l| $l =~ "^BootOrder:" }
                        | get 0?
                        | default ""
                        | str replace --regex "^BootOrder: " ""
                    )
                    let first = (
                        $order
                        | split row ","
                        | get 0?
                        | default ""
                    )
                    if ($num | is-empty) {
                        st "todo" "no Limine entry"
                    } else if $first == $num {
                        st "done" $"Boot($num) is first in BootOrder"
                    } else {
                        st "partial" $"Boot($num) exists but BootOrder starts with ($first) — firmware/Windows may have rewritten it"
                    }
                }
            }
            plan: {|_|
                let bootdir = (if (in-iso) { "/mnt/boot" } else { "/boot" })
                let src = (q [findmnt -no SOURCE $bootdir])
                let disk = (q [lsblk -no PKNAME $src])
                let part = (q [lsblk -no PARTN $src])
                if ($disk | is-empty) {
                    []
                } else {
                    [
                        {
                            sh: ([
                                $"efibootmgr --create --index 0 --disk /dev/($disk) --part ($part) --label Limine --loader '\\EFI\\BOOT\\BOOTX64.EFI'"
                                "rc=$?"
                                "if [ $rc -ne 0 ] && [ $rc -ne 2 ] && [ $rc -ne 5 ]; then exit $rc; fi"
                                "echo \"NVRAM entry written (rc=$rc; 2=no efivarfs, 5=blocked — the removable ESP path still boots)\""
                            ] | str join "\n")
                        }
                    ]
                }
            }
        }
        {
            id: "boot.limine-conf"
            group: "boot"
            task: "limine.conf (one entry)"
            kind: "apply"
            arch: "x86_64"
            does: "write /boot/limine.conf: one entry, root=UUID, subvol=@; ucode rides in the initramfs"
            hint: ""
            check: {|_|
                let f = (tgt boot limine.conf)
                let img = tgt boot initramfs-linux.img | path exists
                if (has-line $f "rootflags=subvol=@") and (has-line $f "root=UUID=[0-9a-f]{8}-") and (has-line $f "boot\\(\\):/initramfs-linux\\.img") and (not (has-line $f "fallback")) and $img {
                    st "done" "one entry, rootflags=@, image present"
                } else {
                    st "todo" "missing or incomplete"
                }
            }
            plan: {|_|
                let rootdev = (if (in-iso) { "/mnt" } else { "/" })
                # findmnt prints btrfs sources as /dev/vda2[/@] — blkid cannot
                # parse that; the UUID column handles it (same trick as subvol-z)
                let uuid = (q [findmnt -no UUID $rootdev])
                # fallback: strip the [/subvol] off the SOURCE and ask blkid
                let uuid = (if ($uuid | is-empty) {
                    let src = q [findmnt -no SOURCE $rootdev] | str replace --regex "\\[.*\\]" ""
                    if ($src | is-empty) {
                        ""
                    } else {
                        q [blkid -s UUID -o value $src]
                    }
                } else {
                    $uuid
                })
                let entry = [
                    "timeout: 1"
                    "default_entry: 1"
                    ""
                    "/Arch Linux"
                    "    protocol: linux"
                    "    path: boot():/vmlinuz-linux"
                    $"    cmdline: root=UUID=($uuid) rootflags=subvol=@ rw loglevel=3"
                    "    module_path: boot():/initramfs-linux.img"
                    ""
                    "# microcode rides inside initramfs-linux.img via the mkinitcpio"
                    "# 'microcode' hook (default HOOKS since v38) — do NOT add a separate"
                    "# module_path for amd-ucode/intel-ucode. https://wiki.archlinux.org/title/Microcode"
                ]
                if ($uuid | is-empty) {
                    [
                        {
                            sh: "echo 'alx: no root UUID yet — findmnt/blkid cannot see the target (iso.mount has not run on this boot?). Mount the target first or re-run the queue from the top, then run boot.limine-conf again. Refusing to write limine.conf with an empty root=UUID.'; exit 1"
                        }
                    ]
                } else [
                    {
                        write: (tgt boot limine.conf)
                        content: (($entry | str join "\n") + "\n")
                    }
                ]
            }
        }
    ]
}

# ---------- tasks: snapshots ----------

def cron-line [subvol: string, tag: string] {
    let when = if $tag == "weekly" { "0 0 * * 0" } else { "0 * * * *" }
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
                let now = (read-file (tgt usr local bin snapshot.nu))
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
                        write: (tgt usr local bin snapshot.nu)
                        content: ($SNAPSHOT_NU | str substring 1..)
                    }
                    {ch: "chmod +x /usr/local/bin/snapshot.nu"}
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
                let en = (if (in-iso) {
                    q [systemctl --root=/mnt is-enabled cronie]
                } else {
                    q [systemctl is-enabled cronie]
                })
                let cur = (if (in-iso) {
                    q [arch-chroot /mnt crontab -l]
                } else {
                    q [crontab -l]
                } | lines | each {|l| $l | str trim })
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
                let cur = (if (in-iso) {
                    q [arch-chroot /mnt crontab -l]
                } else {
                    q [crontab -l]
                } | lines | each {|l| $l | str trim } | where {|l| not ($l | is-empty) })
                let miss = (cron-want | where {|w|
                    not ($cur | any {|c| $c == $w })
                })
                mut lines = $cur
                if not ($cur | any {|c| $c =~ "^CRON_TZ=" }) {
                    $lines = ($CRON_HEAD | lines) ++ $lines
                }
                $lines = ($lines ++ $miss)
                let en = (if (in-iso) {
                    "systemctl enable cronie"
                } else {
                    "systemctl enable --now cronie"
                })
                [
                    {ch: "pacman -S --needed --noconfirm cronie"}
                    {
                        write: "/run/alx/crontab"
                        content: (($lines | str join "\n") + "\n")
                    }
                    {ch: "crontab /run/alx/crontab"}
                    {ch: $en}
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
            task: "fastest mirrors"
            kind: "apply"
            arch: "x86_64"
            does: "reflector --latest 20 --protocol https --sort rate (global)"
            hint: "ALARM keeps its own mirrorlist — edit /etc/pacman.d/mirrorlist by hand there."
            check: {|ctx|
                let n = (file-lines (sp etc pacman.d mirrorlist) | where {|l|
                    $l =~ "^Server = "
                } | length)
                # in the ISO stage the plan installs reflector into the LIVE
                # env (pacstrap uses the host mirrorlist), so probe pacman -Qq
                # directly; the target's package list is still empty then
                let refl_ok = (if (in-iso) {
                    not (q [pacman -Qq reflector] | is-empty)
                } else {
                    has-pkg $ctx.pkgs reflector
                })
                if $refl_ok and $n > 0 {
                    st "done" $"($n) servers"
                } else {
                    st "todo" $"reflector=($refl_ok) servers=($n)"
                }
            }
            plan: {|_|
                let args = (
                    (pref
                        (prefs-load)
                        "reflector-args"
                        "--latest 20 --protocol https --sort rate"
                    )
                )
                [
                    {sh: "pacman -S --needed --noconfirm reflector"}
                    {sh: $"reflector ($args) --save /etc/pacman.d/mirrorlist"}
                ]
            }
        }
    ]
}

# ---------- tasks: mdrv ----------

def user-home [user: string] {

    # getent prints 7 colon-separated fields; home is the 6th
    let raw = (if (in-iso) {
        q [arch-chroot /mnt getent passwd $user]
    } else {
        q [getent passwd $user]
    })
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
                let conf = (tgt etc pacman.conf)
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
                        append: (tgt etc pacman.conf)
                        content: $"[mdrv]\nSigLevel = Optional TrustAll\nServer = ($MDRV_SERVER)/($ctx.arch)\n\n"
                        unless: "^\\[mdrv\\]"
                    }
                    {ch: "pacman -Syu --noconfirm"}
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
                    {ch: "pacman -S --needed --noconfirm base-devel git"}
                    {
                        as: $u
                        ch: "rm -rf /var/tmp/paru-bin && git clone --depth=1 https://aur.archlinux.org/paru-bin.git /var/tmp/paru-bin && cd /var/tmp/paru-bin && makepkg -f --noconfirm"
                    }
                    {
                        ch: "pacman -U --noconfirm /var/tmp/paru-bin/paru-bin-*.pkg.tar.zst"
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
                let repo = (tgt g u27 apps.nuon) | path exists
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
                    {ch: "pacman -S --needed --noconfirm just curl prek git"}
                    {ch: $"install -d -o ($u) -g ($u) /g"}
                ]
                if not ((tgt g u27 apps.nuon) | path exists) {
                    $steps = ($steps ++ [
                        {as: $u, ch: ("mkdir -p /g/u27 && curl -fsSL " + $U27_DIST + " | tar xz -C /g")}
                    ])
                }
                $steps = ($steps ++ [
                    {as: $u, ch: "cd /g/u27 && just bootstrap"}
                ])
                $steps
                $steps
            }
        }
    ]
}

# ---------- ISO-stage helpers + tasks ----------

# reasons a disk is unsafe to wipe; empty list = safe
# the disk the ISO booted from (/dev/... or "" elsewhere): what bootmnt
# sits on — sdb1 -> sdb, loop0 -> loop (copytoram runs airootfs from RAM)
def iso-medium [] {
    let src = (if (q [findmnt -n -o SOURCE /run/archiso/bootmnt] | is-empty) {
        q [findmnt -n -o SOURCE /run/archiso]
    } else {
        q [findmnt -n -o SOURCE /run/archiso/bootmnt]
    })
    $src | str replace --regex "\\d+$" ""
}

# candidate disks for the pre-TUI picker: real disks only, never the ISO
# medium, never loop/rom; note flags what disk-problems would refuse
def disk-choices [] {
    let iso = (iso-medium)
    let raw = q [lsblk --json --paths -o "NAME,SIZE,TYPE,MODEL,MOUNTPOINT"] | from json
    let devs = $raw | get blockdevices? | default []
    mut out = []
    for d in (
        $devs
        | where {|x| ($x.type? | default "") == "disk" and ($x.name? | default "") != $iso }
    ) {
        let mounts = ($d.children? | default [] | each {|k|
            $k.mountpoint? | default ""
        } | where {|m| not ($m | is-empty) })
        let toks = (
            q [lsblk -nb -o SIZE $d.name]
            | split row " "
            | where {|t| $t =~ '^[0-9]+$' }
        )
        let bytes = (
            if ($toks | is-empty) {
                0
            } else {
                $toks | first | into int
            }
        )
        mut note = (
            if ($mounts | is-not-empty) { $"mounted ($mounts | str join ',')" } else { "" }
        )
        if $bytes > 0 and $bytes < 21474836480 {
            $note = (
                if ($note | is-empty) { "smaller than 20 GiB" } else { $"($note) · smaller than 20 GiB" }
            )
        }
        $out = ($out ++ [
            {dev: ($d.name? | default "?"), size: ($d.size? | default "?"), model: ($d.model? | default ""), note: $note}
        ])
    }
    $out
}

def disk-problems [disk: string] {
    let d = $disk | str trim | str replace --regex "^/dev/" ""
    if ($d | is-empty) {
        ["no disk chosen (fill the DISK field)"]
    } else {
        let full = $"/dev/($d)"
        let rows = q [lsblk -nb -o "NAME,SIZE,TYPE,MOUNTPOINT" $full] | lines
        if ($rows | is-empty) {
            [$"($full) does not exist"]
        } else {
            let top = $rows | get 0 | split row " "
            let size = $top | get 1? | default "0"
            let mounts = ($rows | skip 1 | each {|l|
                $l | split row " " | get 3? | default ""
            } | where {|m| not ($m | is-empty) })
            # /dev/sdb1 -> /dev/sdb ; /dev/loop0 -> /dev/loop (RAM, wiping the stick is fine)
            let isodisk = (iso-medium)
            let on_medium = (not ($isodisk | is-empty)) and ($isodisk == $full)
            mut why = []
            if $on_medium {
                $why = ($why ++ ["that is the ISO medium itself"])
            }
            let small = (int-or $size 0) < 21474836480
            if $small {
                $why = ($why ++ ["smaller than 20 GiB"])
            }
            if not ($mounts | is-empty) {
                $why = (
                    $why ++ [
                        $"has mounted partitions: ($mounts | str join ' ') — umount -R first"
                    ]
                )
            }
            $why
        }
    }
}

# {pkgs, why} record written to /run/alx/firmware.nuon by iso.firmware
def fw-scan-record [] {
    let ids = fw-ids | uniq
    {
        pkgs: (fw-map $ids)
        why: ($ids | each {|i| { id: $i, pkgs: (fw-map [$i]) } })
    }
}

# shared fstab completeness check (12 subvols + ESP + swapfile)
def fstab-gaps [] {
    let lines = (file-lines (tgt etc fstab) | where {|l|
        not ($l =~ "^\\s*(#|$)")
    })
    if ($lines | is-empty) {
        ["fstab empty"]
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
        mut why = $miss
        if not $esp { $why = ($why ++ ["ESP"]) }
        if not $swap { $why = ($why ++ ["swapfile"]) }
        $why
    }
}

# hard gate before any ISO queue: preflight must be green
def gate-refusals [] {
    if not (in-iso) {
        []
    } else {
        mut why = []
        let uefi = (q [cat /sys/firmware/efi/fw_platform_size])
        if $uefi != "64" {
            $why = ($why ++ ["not booted in UEFI 64-bit mode"])
        }
        let code = (
            q [
                curl
                -fsS
                --max-time
                8
                -o
                /dev/null
                -w
                "%{http_code}"
                https://geo.mirror.pkgbuild.com/
            ]
        )
        if ($code | is-empty) {
            $why = ($why ++ ["no network — sort out preflight.net first"])
        }
        let sk = (clock-skew)
        let off = (not ($sk | is-empty)) and (($sk | math abs) >= 300)
        if $off {
            $why = ($why ++ [$"clock off by ($sk)s — run preflight.clock"])
        }
        $why
    }
}

# the hidden password prompt runs when the queue touches passwords at all
def needs-passwd [ids: list<string>] {
    ($ids | any {|i| $i == "iso.passwd" }) or ($ids | any {|i| $i == "iso.sshd" })
}

def tasks-iso [] {
    [
        {
            id: "preflight.clock"
            group: "iso"
            task: "clock sane (GPG needs it)"
            kind: "apply"
            arch: "any"
            does: "timedatectl set-ntp true (offline: timedatectl set-time 'YYYY-MM-DD HH:MM')"
            hint: "A clock ~7h off (WIB vs UTC) makes pacman fail with 'gpg key ... in the future'."
            check: {|_|
                let sk = (clock-skew)
                if ($sk | is-empty) {
                    st "partial" "no network — check preflight.net first"
                } else {
                    let abs = $sk | math abs
                    if $abs < 300 {
                        st "done" $"clock within ($abs)s of the mirror"
                    } else {
                        st "todo" $"clock off by ($sk)s — positive means behind"
                    }
                }
            }
            plan: {|_|
                [
                    {sh: "timedatectl set-ntp true"}
                ]
            }
        }
        {
            id: "preflight.net"
            group: "iso"
            task: "network reachable"
            kind: "manual"
            arch: "any"
            does: ""
            hint: "Ethernet just works. Wi-Fi on the ISO console:\n  iwctl station wlan0 scan\n  iwctl station wlan0 connect \"SSID\"\nThen: ping -c1 geo.mirror.pkgbuild.com"
            check: {|_|
                let code = (
                    q [
                        curl
                        -fsS
                        --max-time
                        8
                        -o
                        /dev/null
                        -w
                        "%{http_code}"
                        https://geo.mirror.pkgbuild.com/
                    ]
                )
                if $code == "200" or $code == "301" or $code == "302" {
                    st "done" "geo mirror reachable"
                } else {
                    st "todo" "no net (curl failed)"
                }
            }
            plan: {|_| [] }
        }
        {
            id: "preflight.uefi"
            group: "iso"
            task: "UEFI 64-bit boot"
            kind: "manual"
            arch: "x86_64"
            does: ""
            hint: "Reboot the ISO and pick the UEFI entry. Test: ls /sys/firmware/efi/efivars must exist."
            check: {|_|
                if (q [cat /sys/firmware/efi/fw_platform_size]) == "64" {
                    st "done" "UEFI 64-bit"
                } else {
                    st "todo" "not UEFI (or 32-bit) — BIOS installs are out of scope"
                }
            }
            plan: {|_| [] }
        }
        {
            id: "preflight.ram"
            group: "iso"
            task: "enough RAM (>= 1 GiB)"
            kind: "manual"
            arch: "any"
            does: ""
            hint: "copytoram=auto needs RAM >= ISO size; the cowspace grows on demand."
            check: {|_|
                let raw = (
                    q [grep MemTotal /proc/meminfo]
                    | str replace --regex "^MemTotal:\\s*" ""
                    | str replace --regex "\\s.*$" ""
                )
                let mib = (int-or $raw 0) / 1024 | into int
                if $mib >= 1024 {
                    st "done" $"($mib) MiB"
                } else {
                    st "todo" $"($mib) MiB — too small"
                }
            }
            plan: {|_| [] }
        }
        {
            id: "iso.disk"
            group: "iso"
            task: "partition DISK (WIPES IT)"
            kind: "apply"
            arch: "x86_64"
            does: "sgdisk --zap-all <disk>; ESP 1 GiB (ef00) + root, rest"
            hint: "GPT · ESP 1 GiB · btrfs root. The TUI asks you to type the device name before this runs, and refuses disks that are mounted, tiny, or the ISO medium itself."
            check: {|ctx|
                let why = (disk-problems $ctx.s.disk)
                let d = $ctx.s.disk | str trim | str replace --regex "^/dev/" ""
                let t1 = (q [
                    lsblk
                    -nb
                    -o
                    PARTTYPENAME
                    (part-path $d 1)
                ] | str trim)
                let t2 = (q [
                    lsblk
                    -nb
                    -o
                    PARTTYPENAME
                    (part-path $d 2)
                ] | str trim)
                let made = ($t1 == "EFI System") and ($t2 == "Linux filesystem")
                if ($why | is-empty) and not $made {
                    st "todo" "safe to wipe — read the plan first"
                } else if $made {
                    st "done" "partitioned"
                } else {
                    st "partial" ($why | str join "; ")
                }
            }
            plan: {|ctx|
                let d = $ctx.s.disk | str trim | str replace --regex "^/dev/" ""
                [
                    {sh: $"sgdisk --zap-all /dev/($d)"}
                    {sh: $"sgdisk -n 1:0:+1G -t 1:ef00 -n 2:0:0 /dev/($d)"}
                    {sh: $"partprobe /dev/($d)"}
                ]
            }
        }
        {
            id: "iso.fs"
            group: "iso"
            task: "mkfs ESP + root (ALX)"
            kind: "apply"
            arch: "x86_64"
            does: "mkfs.fat -n ESP on part1; mkfs.btrfs -L ALX on part2"
            hint: "FAT label must not be 'EFI' (firmware bug) — hence ESP. Root label ALX."
            check: {|ctx|
                let d = $ctx.s.disk | str trim | str replace --regex "^/dev/" ""
                let fat = (q [
                    lsblk
                    -nb
                    -o
                    "FSTYPE,LABEL"
                    (part-path $d 1)
                ] | str trim)
                let btr = (q [
                    lsblk
                    -nb
                    -o
                    "FSTYPE,LABEL"
                    (part-path $d 2)
                ] | str trim)
                if ($fat =~ "vfat") and ($fat =~ "ESP") and ($btr =~ "btrfs") and ($btr =~ "ALX") {
                    st "done" "ESP + ALX"
                } else {
                    st "todo" $"p1=($fat) p2=($btr)"
                }
            }
            plan: {|ctx|
                let d = $ctx.s.disk | str trim | str replace --regex "^/dev/" ""
                [
                    {sh: $"mkfs.fat -F 32 -n ESP (part-path $d 1)"}
                    {sh: $"mkfs.btrfs -f -L ALX (part-path $d 2)"}
                ]
            }
        }
        {
            id: "iso.subvol"
            group: "iso"
            task: "12 subvolumes"
            kind: "apply"
            arch: "x86_64"
            does: "create @ @home @db @log @snapshots @swap @g @m @o @c @x @z on the top level"
            hint: ""
            check: {|ctx|
                let d = $ctx.s.disk | str trim | str replace --regex "^/dev/" ""
                let top = "/run/alx-chk"
                let script = $"mkdir -p ($top) && mount (part-path $d 2) ($top) && btrfs subvolume list ($top) | wc -l && umount ($top) && rmdir ($top)"
                let n = (int-or (q [sh -c $script]) 0)
                if $n >= 12 {
                    st "done" $"($n) subvolumes"
                } else {
                    st "todo" $"($n)/12 subvolumes"
                }
            }
            plan: {|ctx|
                let d = $ctx.s.disk | str trim | str replace --regex "^/dev/" ""
                let top = "/run/alx-top"
                mut steps = [
                    {sh: $"mkdir -p ($top) && mount (part-path $d 2) ($top)"}
                ]
                for s in $SUBVOLS {
                    $steps = (
                        $steps ++ [
                            {
                                sh: $"btrfs subvolume create ($top)/($s) 2>/dev/null || true"
                            }
                        ]
                    )
                }
                $steps = ($steps ++ [
                    {sh: $"umount ($top) && rmdir ($top)"}
                ])
                $steps
            }
        }
        {
            id: "iso.mount"
            group: "iso"
            task: "mount everything under /mnt"
            kind: "apply"
            arch: "x86_64"
            does: "umount -R /mnt; mount @ + 11 subvols with final options; ESP at /mnt/boot; chattr +C /mnt/db"
            hint: ""
            check: {|_|
                let n = q [findmnt -R /mnt] | lines | length
                let rootok = (q [findmnt -no OPTIONS /mnt]) =~ "subvol=/@"
                if $rootok and $n >= 13 {
                    st "done" $"($n - 1) mounts"
                } else {
                    st "todo" $"root=@=($rootok) findmnt-lines=($n)"
                }
            }
            plan: {|ctx|
                let d = $ctx.s.disk | str trim | str replace --regex "^/dev/" ""
                let dev = (part-path $d 2)
                [
                    {sh: "swapoff /mnt/swap/swapfile 2>/dev/null || true"}
                    {sh: "umount -R /mnt 2>/dev/null || true"}
                    {
                        sh: $"mount -o noatime,compress=zstd:1,subvol=/@ ($dev) /mnt"
                    }
                    {
                        sh: "mkdir -p /mnt/{boot,g,m,o,c,x,z,db,home,var/log,.snapshots,swap,n}"
                    }
                    {
                        sh: $"mount -o noatime,compress=zstd:1,subvol=/@home ($dev) /mnt/home"
                    }
                    {
                        sh: $"mount -o noatime,compress=zstd:1,subvol=/@log ($dev) /mnt/var/log"
                    }
                    {sh: $"mount -o subvol=/@db ($dev) /mnt/db"}
                    {sh: $"mount -o subvol=/@snapshots ($dev) /mnt/.snapshots"}
                    {sh: $"mount -o subvol=/@swap ($dev) /mnt/swap"}
                    {
                        sh: $"mount -o noatime,compress=zstd:1,subvol=/@g ($dev) /mnt/g"
                    }
                    {
                        sh: $"mount -o noatime,compress=zstd:1,subvol=/@m ($dev) /mnt/m"
                    }
                    {
                        sh: $"mount -o noatime,compress=zstd:1,subvol=/@o ($dev) /mnt/o"
                    }
                    {
                        sh: $"mount -o noatime,compress=zstd:1,subvol=/@c ($dev) /mnt/c"
                    }
                    {
                        sh: $"mount -o noatime,compress=zstd:1,subvol=/@x ($dev) /mnt/x"
                    }
                    {
                        sh: $"mount -o noatime,compress=zstd:1,subvol=/@z ($dev) /mnt/z"
                    }
                    {sh: $"mount (part-path $d 1) /mnt/boot"}
                    {sh: "chattr +C /mnt/db"}
                ]
            }
        }
        {
            id: "iso.swap"
            group: "iso"
            task: "swapfile on @swap"
            kind: "apply"
            arch: "any"
            does: "btrfs mkswapfile --size NG /mnt/swap/swapfile; chmod 600; swapon"
            hint: ""
            check: {|ctx|
                let size = (int-or (q [stat -c %s /mnt/swap/swapfile]) 0)
                let want = (want-gib $ctx.s.swap)
                let active = ((q [swapon --show=NAME --noheadings] | lines | any {|l|
                    $l =~ "swapfile"
                }))
                if $size == $want and $active {
                    st "done" $"($ctx.s.swap) GiB active"
                } else {
                    st "todo" $"size=($size / 1073741824 | into int)G active=($active)"
                }
            }
            plan: {|ctx|
                [
                    {sh: "rm -f /mnt/swap/swapfile"}
                    {
                        sh: $"btrfs filesystem mkswapfile --size ($ctx.s.swap)G /mnt/swap/swapfile"
                    }
                    {sh: "chmod 600 /mnt/swap/swapfile"}
                    {sh: "swapon /mnt/swap/swapfile"}
                ]
            }
        }
        {
            id: "iso.firmware"
            group: "iso"
            task: "firmware scan"
            kind: "apply"
            arch: "any"
            does: "scan lspci/lsusb vendor ids, write the recommended linux-firmware-* list to /run/alx/firmware.nuon"
            hint: "The file is a plain nuon record: edit the pkgs list before running iso.pacstrap if you disagree with the scan."
            check: {|_|
                if ("/run/alx/firmware.nuon" | path exists) {
                    let rec = (open /run/alx/firmware.nuon)
                    st "done" ($rec.pkgs? | default [] | str join " ")
                } else {
                    st "todo" "not scanned yet"
                }
            }
            plan: {|_|
                let saved = (pref (prefs-load) "firmware-pkgs" [])
                let scan = fw-scan-record | get pkgs? | default []
                let fw = if ($saved | is-empty) { $scan } else { $saved }
                [
                    {sh: "mkdir -p /run/alx"}
                    {
                        write: "/run/alx/firmware.nuon"
                        content: (({pkgs: $fw} | to nuon) + "\n")
                    }
                ]
            }
        }
        {
            id: "iso.cache"
            group: "iso"
            task: "SSD pacman cache"
            kind: "apply"
            arch: "any"
            does: "bind n/pacman/{pkg,sync} from the external SSD into /mnt (and /n) so pacstrap reads/writes the cache"
            hint: "Scans partitions for a n/pacman/x86_64/pkg directory; none found = plain network install."
            check: {|_|
                let src = (q [findmnt -rn -o SOURCE /mnt/var/cache/pacman/pkg])
                if not ($src | is-empty) {
                    st "done" $"bound from ($src)"
                } else {
                    st "todo" "not bound — pacstrap downloads from the network"
                }
            }
            plan: {|_|
                [
                    {
                        sh: ([
                            "if src=\$(findmnt -rn -o SOURCE /mnt/var/cache/pacman/pkg); then echo \"alx: cache already bound from \$src\"; exit 0; fi"
                            "mkdir -p /run/alx-ssd"
                            "ssd=\$(findmnt -rn -o SOURCE /run/alx-ssd 2>/dev/null)"
                            "if [ -z \"\$ssd\" ]; then"
                            "    for p in \$(lsblk -rno NAME,TYPE,FSTYPE,MOUNTPOINT | awk '\$2==\"part\" && \$3!=\"\" && \$4==\"\" {print \"/dev/\"\$1}'); do"
                            "        mount -o ro \"\$p\" /run/alx-ssd 2>/dev/null || continue"
                            "        if [ -d /run/alx-ssd/n/pacman/x86_64/pkg ]; then ssd=\"\$p\"; umount /run/alx-ssd; break; fi"
                            "        umount /run/alx-ssd"
                            "    done"
                            "fi"
                            "if [ -z \"\$ssd\" ]; then echo 'alx: no SSD carrying n/pacman/x86_64 found — staying online'; exit 0; fi"
                            "if ! findmnt -rn -o SOURCE /run/alx-ssd >/dev/null 2>&1; then"
                            "    mount \"\$ssd\" /run/alx-ssd 2>/dev/null || { echo \"alx: cannot mount \$ssd rw — network install\"; exit 0; }"
                            "fi"
                            "mkdir -p /mnt/n /mnt/var/cache/pacman/pkg /mnt/var/lib/pacman/sync"
                            "mount --bind /run/alx-ssd/n /mnt/n"
                            "mount --bind /mnt/n/pacman/x86_64/pkg /mnt/var/cache/pacman/pkg"
                            "mount --bind /mnt/n/pacman/x86_64/sync /mnt/var/lib/pacman/sync"
                            "echo \"alx: pacman cache bound from \$ssd -> /mnt/var/cache/pacman/pkg + /mnt/var/lib/pacman/sync (+ /n)\""
                        ] | str join "\n")
                    }
                ]
            }
        }
        {
            id: "iso.fstab"
            group: "iso"
            task: "genfstab (overwrite)"
            kind: "apply"
            arch: "x86_64"
            does: "genfstab -U /mnt > /mnt/etc/fstab; + swapfile line"
            hint: "Overwrites on purpose — >> would duplicate lines on every re-run."
            check: {|_|
                let why = (fstab-gaps)
                if ($why | is-empty) {
                    st "done" "12 subvols + ESP + swapfile"
                } else {
                    st "partial" $"missing: ($why | str join ', ')"
                }
            }
            plan: {|_|
                [
                    {
                        sh: "mkdir -p /run/alx; genfstab -U /mnt > /run/alx/fstab.all"
                    }
                    {
                        sh: ([
                            "k=/run/alx/fstab-keep.nuon"
                            "if [ -f \"$k\" ]; then keep=$(grep -o '\"[^\"]*\"' \"$k\" | tr -d '\"' | paste -sd '|'); else keep='/|/home|/db|/var/log|/.snapshots|/swap/swapfile|/boot|/g|/m|/o|/c|/x|/z'; fi"
                            "awk -v keep=\"$keep\" 'BEGIN{n=split(keep,K,\"|\")} /^#/ {if (!h) {print; h=1}; next} {for(i=1;i<=n;i++) if ($2==K[i] || $1==K[i]) {print; next}}' /run/alx/fstab.all > /mnt/etc/fstab"
                            "echo \"alx: fstab written ($(grep -c -v '^#' /mnt/etc/fstab) mounts kept)\""
                        ] | str join "\n")
                    }
                    {
                        append: "/mnt/etc/fstab"
                        content: "/swap/swapfile none swap defaults 0 0\n"
                        unless: "^/swap/swapfile\\s"
                    }
                ]
            }
        }
        {
            id: "iso.pacstrap"
            group: "iso"
            task: "pacstrap the base system"
            kind: "apply"
            arch: "x86_64"
            does: "pacstrap -K /mnt base linux + the full extra list + firmware from the scan"
            hint: "Run iso.firmware first; edit /run/alx/firmware.nuon to adjust the firmware list."
            check: {|ctx|
                let miss = base-want | where {|p| not ($p in $ctx.pkgs) }
                if ($miss | is-empty) {
                    st "done" "all present"
                } else {
                    st "todo" $"missing ($miss | str join ' ')"
                }
            }
            plan: {|_|
                let want = (pkgs-want)
                let fw = if ("/run/alx/firmware.nuon" | path exists) {
                    open "/run/alx/firmware.nuon" | get pkgs? | default []
                } else { [] }
                let all = $want ++ $fw ++ [limine efibootmgr] | uniq
                [
                    {sh: $"pacstrap -K /mnt ($all | str join ' ')"}
                ]
            }
        }
        {
            id: "iso.passwd"
            group: "iso"
            task: "passwords root + user"
            kind: "apply"
            arch: "any"
            does: "chpasswd root+user inside the chroot from the 0600 tmpfs file (the TUI collects them hidden)"
            hint: "Collected by the TUI when this task is picked; never shown, never logged, deleted right after."
            check: {|ctx|
                let root = (pw-set (tgt etc shadow) "root")
                let user = (pw-set (tgt etc shadow) $ctx.s.user)
                if $root and $user {
                    st "done" "root + user set"
                } else {
                    st "todo" $"root=($root) ($ctx.s.user)=($user)"
                }
            }
            plan: {|_|
                [
                    {ch: $"chpasswd < (pass-file)"}
                    {ch: $"rm -f (pass-file)"}
                ]
            }
        }
        {
            id: "iso.sshd"
            group: "iso"
            task: "ssh into the ISO (optional)"
            kind: "apply"
            arch: "any"
            does: "set a temp root password on the ISO host (hidden prompt); sshd is already enabled; print the IP"
            hint: "Then: ssh root@<ip> — a much better keyboard for the rest of the install. The password dies with the ISO session."
            check: {|_|
                let en = (q [systemctl is-active sshd])
                let pw = (pw-set /etc/shadow "root")
                if $en == "active" and $pw {
                    st "done" "sshd active, root password set"
                } else {
                    st "todo" $"sshd=($en) root-pw=($pw)"
                }
            }
            plan: {|_|
                [
                    {sh: $"grep '^root:' (pass-file) | chpasswd"}
                    {sh: "ip -brief address show"}
                ]
            }
        }
        {
            id: "iso.finish"
            group: "iso"
            task: "unmount + reboot hint"
            kind: "apply"
            arch: "any"
            does: "swapoff; umount -R /mnt; then reboot when you are ready"
            hint: "After reboot the machine boots the installed system (Limine). Run alx again there for the post-install checklist."
            check: {|_|
                let n = q [findmnt -R /mnt] | lines | length
                if $n <= 1 {
                    st "done" "/mnt clean — reboot when ready"
                } else {
                    st "todo" $"($n - 1) mounts still under /mnt"
                }
            }
            plan: {|_|
                [
                    {sh: "swapoff -a 2>/dev/null || true"}
                    {sh: "umount -R /mnt"}
                    {
                        sh: "echo 'unmounted. reboot with: systemctl reboot (or poweroff)'"
                    }
                ]
            }
        }
    ]
}

# ---------- the registry ----------

# priority class shown in the TUI (column prio) — execution order is the
# registry order; this is the "how important is this row" answer:
#   1 gate   (must be healthy before anything downloads or wipes)
#   2 core   (builds the system: ISO stage, base config, storage, mirrors
#            before pacstrap)
#   3 boot   (bootloader — without it nothing boots)
#   4 extra  (post-install niceties: snapshots, mdrv, mirrors when booted)
#   5 last   (passwords/sshd/finish — end of the queue; sshd is optional)
def prio-of [id: string, iso: bool] {
    if ($id =~ '^preflight\.') or ($id == 'base.wifi') {
        '1'
    } else if $id =~ '^(base\.passwd|iso\.(passwd|sshd|finish))$' {
        '5'
    } else if $id =~ '^boot\.' {
        '3'
    } else if $id == 'mirrors.reflector' {
        # feeds pacstrap's downloads when installing; a tweak afterwards
        if $iso { '2' } else { '4' }
    } else if $id =~ '^(snapshots?|mdrv)\.' {
        '4'
    } else {
        '2'
    }
}

# the ISO execution order as a pure function so tests can pin it:
# preflights -> iso.* build steps -> reflector (fresh mirrorlist BEFORE
# pacstrap downloads ~300 MB of kernel+firmware) -> pacstrap -> fstab ->
# post-install chroot tasks -> passwd/sshd/finish
def iso-queue [iso: table, rest: table] {
    let late_ids = ['iso.passwd', 'iso.sshd', 'iso.finish']
    let late = $iso | where {|t| $t.id in $late_ids }
    let early = $iso | where {|t| $t.id not-in $late_ids }
    let refl = $rest | where {|t| $t.id == 'mirrors.reflector' }
    let body = $rest | where {|t| $t.id != 'mirrors.reflector' }
    let hit = $early | enumerate | where {|r| $r.item.id == 'iso.pacstrap' }
    if ($hit | is-empty) {
        # no pacstrap in the given set — keep everything in order
        ($early ++ $refl ++ $body ++ $late)
    } else {
        let i = $hit | get 0.index
        let pac = $hit | get 0.item
        (
            ($early | first $i) ++ $refl ++ [$pac] ++ ($early | skip ($i + 1)) ++ $body ++ $late
        )
    }
}

def tasks [] {
    mut all = (
        (tasks-base) ++ (tasks-storage) ++ (tasks-boot) ++ (tasks-snapshots) ++ (tasks-mirrors) ++ (tasks-mdrv)
    )
    if (in-iso) {
        # dedicated ISO tasks run FIRST (they build the target), the
        # post-install tasks chroot into it after pacstrap, and the
        # passwd/sshd/finish trio runs at the very end
        $all = (iso-queue (tasks-iso) $all)
        $all = (
            $all
            | where {|t| not ($t.id in ["base.pkgs", "base.passwd", "storage.fstab"]) }
        )
    }
    $all
    | where {|t| $t.arch == "any" or $t.arch == (arch) }
    | each {|t| $t | insert prio (prio-of $t.id (in-iso)) }
}

# ---------- settings ----------

def or-default [v: string, d: string] {
    let t = $v | str trim
    if ($t | is-empty) { $d } else { $t }
}

# ---------- preferences ----------
# scaffolded on first run and safe to edit by hand between runs. Lives in
# the target (/mnt/etc/alx/iso.nuon on the ISO, /etc/alx/prefs.nuon once
# booted) so the installed system inherits it; a mirror on the SSD cache
# (n/alx/prefs.nuon) survives reboot-back-into-ISO and is merged too.
# prefs live on tmpfs (/run/alx) until the target is mounted — writing
# /mnt/etc before iso.mount would land on the ISO overlay and vanish
# under the real mount; once mounted, every save mirrors there too
def prefs-path [] {
    if (in-iso) {
        "/run/alx/iso.nuon"
    } else {
        sp etc alx prefs.nuon
    }
}

def tgt-prefs-path [] {
    tgt etc alx iso.nuon
}

# is the mounted target usable for chroot/mirror writes?
def tgt-mounted [] {
    (in-iso) and (not ((q [findmnt -rn -o TARGET /mnt]) | is-empty))
}

def prefs-load [] {
    let ssd = (if (in-iso) and ("/run/alx-ssd/n/alx/prefs.nuon" | path exists) {
        "/run/alx-ssd/n/alx/prefs.nuon"
    } else {
        ""
    })
    let tgtf = (if (tgt-mounted) and ((tgt-prefs-path) | path exists) {
        (tgt-prefs-path)
    } else {
        ""
    })
    # later sources win: tmpfs answers beat the mounted target, which
    # beats the SSD mirror
    let sources = (
        [$ssd, $tgtf, (prefs-path)]
        | where {|p| not ($p | is-empty) }
        | where {|p| $p | path exists }
    )
    mut p = {}
    for f in $sources {
        let rec = (try { open $f } catch { {} })
        $p = ($p | merge $rec)
    }
    $p
}

def prefs-save [p: record] {
    let f = (prefs-path)
    mkdir ($f | path dirname)
    $p | to nuon | save -f $f
    # mirror onto the mounted target (survives reboot-to-ISO) and onto
    # the SSD cache when it is bound
    if (tgt-mounted) {
        try {
            let t = (tgt-prefs-path)
            mkdir ($t | path dirname)
            $p | to nuon | save -f $t
        } catch {|_|

        }
    }
    let m = "/run/alx-ssd/n/alx"
    if ($m | path exists) {
        try {
            mkdir $m
            $p | to nuon | save -f ($m | path join prefs.nuon)
        } catch {|_|

        }
    }
}

def prefs-save-settings [s: record] {
    try {

        # skip only travels when the caller supplies it — TUI form saves
        # must never wipe a skip set they don't know about
        let sk = if "skip" in $s { {skip: $s.skip} } else { {} }
        prefs-save ((prefs-load) | merge {
            hostname: $s.hostname
            swap: $s.swap
            user: $s.user
            disk: $s.disk
        } | merge $sk)
    } catch {|_|

    }
}

def pref [p: record, field: string, default] {
    if $field in $p {
        $p | get $field
    } else {
        $default
    }
}

# the 13 mounts that belong in the target fstab by default (binds are
# runtime-only and live on the SSD, not in fstab)
def fstab-default-keep [] {
    [
        "/"
        "/home"
        "/db"
        "/var/log"
        "/.snapshots"
        "/swap/swapfile"
        "/boot"
        "/g"
        "/m"
        "/o"
        "/c"
        "/x"
        "/z"
    ]
}

def default-settings [] {
    let host = (
        if (in-iso) { "archlinux" } else { or-default (read-file (sp etc hostname)) "archlinux" }
    )
    let user = or-default ($env.SUDO_USER? | default "") "ua"
    mut d = {
        hostname: $host
        swap: 8
        user: $user
        disk: ""
    }
    # persisted preferences (previous session, same or previous boot)
    let p = (prefs-load)
    $d = {
        hostname: (or-default ((pref $p "hostname" "") | into string) $d.hostname)
        swap: (int-or ((pref $p "swap" "") | into string) $d.swap)
        user: (or-default ((pref $p "user" "") | into string) $d.user)
        disk: (or-default ((pref $p "disk" "") | into string) $d.disk)
    }
    {
        hostname: (or-default ($env.ALX_HOSTNAME? | default "") $d.hostname)
        swap: (int-or ($env.ALX_SWAP? | default "") $d.swap)
        user: (or-default ($env.ALX_USER? | default "") $d.user)
        disk: (or-default ($env.ALX_DISK? | default "") $d.disk)
    }
}

# settings as the TUI hands them back: textbox strings (disk only on the ISO)
def settings-from [
    host: string
    swap: string
    user: string
    disk: string
    fallback: record
] {
    let h = (or-default $host $fallback.hostname)
    let u = (or-default $user $fallback.user)
    let n = (int-or $swap $fallback.swap)
    let dk = $disk | str trim | str replace --regex "^/dev/" ""
    {
        hostname: (
            if ($h =~ "^[A-Za-z0-9][A-Za-z0-9.-]*$") { $h } else { $fallback.hostname }
        )
        swap: (if $n > 0 and $n < 512 { $n } else { $fallback.swap })
        user: (if ($u =~ "^[a-z_][a-z0-9_-]*$") { $u } else { $fallback.user })
        disk: (if ($dk | is-empty) { $fallback.disk } else { $dk })
    }
}

def settings-from-state [state: record] {
    (settings-from
        ($state.values.host? | default "")
        ($state.values.swap? | default "")
        ($state.values.user? | default "")
        ($state.values.disk? | default "")
        (default-settings)
    )
}

# ---------- rows ----------

def status-cell [r: record] {
    if $r.running {
        "»"
    } else {
        match $r.state {
            done => "✓"
            partial => "◐"
            blocked => "-"
            skipped => "-"
            _ => "✗"
        }
    }
}

# hard prerequisites: tasks that must be done first. Checked live in
# check-all, the task card and launch-checked; deps on tasks missing
# from the current registry (iso.* when booted) are dropped
def depends-on [id: string] {
    let map = {
        "iso.fs": ["iso.disk"]
        "iso.subvol": ["iso.fs"]
        "iso.mount": ["iso.subvol"]
        "iso.swap": ["iso.mount"]
        "iso.pacstrap": ["iso.mount" "iso.firmware"]
        "iso.fstab": ["iso.mount"]
        "iso.passwd": ["base.user" "iso.pacstrap"]
        "iso.sshd": ["iso.passwd"]
        "storage.swapfile": ["iso.mount"]
        "storage.nocow-db": ["iso.mount"]
        "storage.subvol-z": ["iso.mount"]
        "storage.data-roots": ["iso.mount" "iso.pacstrap"]
        "boot.limine": ["iso.pacstrap"]
        "boot.nvram": ["boot.limine"]
        "boot.limine-conf": ["boot.limine"]
        "snapshot.script": ["iso.pacstrap"]
        "snapshot.cron": ["snapshot.script"]
        "mdrv.repo": ["iso.pacstrap"]
        "mdrv.paru": ["mdrv.repo" "base.user"]
        "mdrv.u27": ["mdrv.paru"]
    }
    let deps = (
        if $id in $map {
            $map | get $id
        } else {
            []
        }
    )
    $deps | where {|d| not (find-task $d | is-empty) }
}

def missing-deps [id: string, rows: list<any>] {
    depends-on $id | where {|d|
        let r = $rows | where {|x| $x.id == $d } | get 0? | default {}
        ($r.state? | default "") != "done"
    }
}

# the details-dialog body: what/why, prerequisite live states, the plan
def task-card [row: record, s: record, rows: list<any>] {
    try {
        task-card-inner $row $s $rows
    } catch {|e|
        [
            $"($row.id? | default '?') — card failed"
            $"($e.msg | str substring 0..80)"
        ] | str join "\n"
    }
}

def task-card-inner [row: record, s: record, rows: list<any>] {
    mut out = [
        $"($row.task? | default ($row.id? | default '?')) — ($row.does? | default '')"
        $"state: ($row.state? | default '?')   prio: ($row.prio? | default '?')   ($row.detail? | default '')"
    ]
    let deps = depends-on ($row.id? | default "")
    if ($deps | is-empty) {
        $out = ($out ++ [""] ++ ["prerequisites: none"])
    } else {
        $out = ($out ++ [""] ++ ["prerequisites:"])
        for d in $deps {
            let dr = (
                $rows
                | where {|x| $x.id == $d }
                | get 0?
                | default {}
            )
            let mark = (status-cell $dr)
            $out = ($out ++ [$"  ($mark) ($d) — ($dr.state? | default '?')"])
        }
    }
    if not (($row.hint? | default "") | is-empty) {
        let hand = $row.hint | lines | each {|l| $"  ($l)" }
        $out = ($out ++ [""] ++ ["by hand:"] ++ $hand)
    }
    let t = find-task ($row.id? | default "")
    let miss = tools-missing ($row.id? | default "")
    if ($row.kind? | default "") == "apply" and (($row.state? | default "") != "done") and (not ($t | is-empty)) {
        if not ($miss | is-empty) {
            $out = (
                $out ++ [""] ++ [
                    $"will run: not planned — missing tools: ($miss | str join ', ')"
                ]
            )
        } else {
            $out = ($out ++ [""] ++ ["will run:"] ++ (plan-lines $t $s))
        }
    }
    if not (($row.last? | default "") | is-empty) {
        $out = ($out ++ [""] ++ [$"last run: exit ($row.last)"])
    }
    $out | str join "\n"
}

# firmware list for the form: a prefs edit wins, else the live scan
def firmware-pref [] {
    let saved = (pref (prefs-load) "firmware-pkgs" [])
    if not ($saved | is-empty) {
        $saved | str join " "
    } else {
        (
            fw-scan-record
            | get pkgs?
            | default []
            | str join " "
        )
    }
}

# the install package list: a prefs edit wins, else base-want
def pkgs-want [] {
    let saved = (pref (prefs-load) "pkgs" [])
    if not ($saved | is-empty) {
        $saved
    } else {
        base-want
    }
}

# editable fields per task, prefilled — the dialog is the "these are the
# values that will apply, change any you want" confirmation; empty =
# confirm-only card
def form-fields [row: record, s: record] {
    let p = (prefs-load)
    match $row.id {
        "base.hostname" => [
            {id: "hostname", title: "hostname", value: $s.hostname}
        ]
        "base.timezone" => [
            {
                id: "timezone"
                title: "timezone (Zoneinfo path)"
                value: (pref $p "timezone" "Asia/Jakarta")
            }
        ]
        "base.locale" => [
            {
                id: "locales"
                title: "extra locales (space separated)"
                value: ((pref $p "extra-locales" []) | str join " ")
            }
        ]
        "base.vconsole" => [
            {
                id: "keymap"
                title: "KEYMAP"
                value: (pref $p "keymap" "us")
            }
        ]
        "base.user" => [
            {id: "user", title: "user name", value: $s.user}
        ]
        "base.sudoers" => [
            {
                id: "sudoers_mode"
                title: "wheel sudo mode (nopasswd / password)"
                value: (pref $p "sudoers-mode" "nopasswd")
            }
        ]
        "iso.swap" | "storage.swapfile" => [
            {
                id: "swap"
                title: "swap GiB"
                value: ($s.swap | into string)
            }
        ]
        "iso.firmware" | "base.firmware" => [
            {
                id: "firmware_pkgs"
                title: "firmware packages (space separated)"
                value: (firmware-pref)
            }
        ]
        "iso.pacstrap" | "base.pkgs" => [
            {
                id: "pkgs"
                title: "install packages (space separated)"
                value: (pkgs-want | str join " ")
            }
        ]
        "mirrors.reflector" => [
            {
                id: "reflector_args"
                title: "reflector arguments"
                value: (
                    (pref
                        $p
                        "reflector-args"
                        "--latest 20 --protocol https --sort rate"
                    )
                )
            }
        ]
        "iso.disk" => [
            {
                id: "confirm"
                title: $"type ($s.disk) to confirm the WIPE"
                value: ""
            }
        ]
        _ => []
    }
}

# per-task LIVE-HOST tool requirements. The guard runs BEFORE a task's
# own check/plan: a task whose tools are missing is marked
# "missing tools: ..." without executing anything, instead of failing
# mid-external (which used to take the preview pane down with it).
# Only live-system binaries are listed — chroot-side tools come with
# the target after iso.pacstrap.
def task-tools [] {
    {
        "base.pacman-key": [pacman]
        "base.hostname": []
        "base.timezone": []
        "base.locale": []
        "base.vconsole": []
        "base.user": []
        "base.passwd": [passwd, getent]
        "base.sudoers": []
        "base.networkmanager": []
        "base.wifi": [nmcli]
        "base.firmware": [lspci, lsusb]
        "base.pkgs": [pacman]
        "storage.swapfile": [stat, lsattr, swapon, btrfs]
        "storage.fstab": []
        "storage.mountopts": [findmnt]
        "storage.nocow-db": [lsattr, chattr]
        "storage.subvol-z": [findmnt, blkid, btrfs, mount]
        "storage.data-roots": [findmnt]
        "boot.limine": [pacman]
        "boot.nvram": [efibootmgr, findmnt, lsblk]
        "boot.limine-conf": [findmnt, blkid]
        "snapshot.script": []
        "snapshot.cron": [crontab, systemctl]
        "mirrors.reflector": [pacman, reflector]
        "mdrv.repo": [pacman]
        "mdrv.paru": [pacman]
        "mdrv.u27": [pacman, curl]
        "preflight.clock": [timedatectl]
        "preflight.net": [curl]
        "preflight.uefi": []
        "preflight.ram": []
        "preflight.tools": []
        "iso.disk": [lsblk, sgdisk, partprobe]
        "iso.fs": [mkfs.fat, mkfs.btrfs, lsblk]
        "iso.subvol": [mount, btrfs, umount]
        "iso.mount": [mount, umount, findmnt, chattr]
        "iso.swap": [btrfs, chmod, swapon]
        "iso.firmware": [lspci, lsusb]
        "iso.cache": [findmnt, mount, lsblk]
        "iso.pacstrap": [pacstrap]
        "iso.fstab": [genfstab]
        "iso.passwd": []
        "iso.sshd": [ip]
        "iso.finish": [umount, swapoff]
    }
}

def tools-missing [id: string] {
    let map = (task-tools)
    let want = (
        if $id in ($map | columns) {
            $map | get $id
        } else {
            []
        }
    )
    $want | where {|b| (which $b | is-empty) }
}

# registry ids in dependency order — depends-on carries forward
# references, so file order alone cannot drive a single dep-aware pass
def topo-ids [] {
    let ids = tasks | get id
    mut placed = []
    mut pending = $ids
    while not ($pending | is-empty) {
        let ready = ($pending | where {|i|
            (depends-on $i | all {|d| $d in $placed })
        })
        if ($ready | is-empty) {
            $placed = ($placed ++ $pending) # defensive: a cycle must not hang the build
            break
        } else {
            $placed = ($placed ++ $ready)
            $pending = ($pending | where {|i| not ($i in $ready) })
        }
    }
    $placed
}

# the wizard's persistent skip-set (Q: skip survives reboots; reset with
# alx reset-skip <id|all>)
def skip-set [] {
    let p = (prefs-load)
    if "skip" in $p {
        $p | get skip
    } else {
        []
    }
}

def reset-skip-impl [id: string] {
    mut keep = (skip-set)
    if $id == "all" {
        $keep = []
    } else {
        $keep = ($keep | where {|i| $i != $id })
    }
    let p = (prefs-load)
    let p2 = (
        if "skip" in $p {
            $p | reject skip
        } else {
            $p
        }
    )
    prefs-save ($p2 | insert skip $keep)
    if ($keep | is-empty) {
        print "skip set: (empty)"
    } else {
        print $"skip set: ($keep | str join ', ')"
    }
}

# wizard entry: settings from prefs (what the TUI forms / CLI kv args
# saved) on top of the defaults
def settings-load [] {
    let base = (default-settings)
    let p = (prefs-load)
    let host = (
        if "hostname" in $p {
            $p | get hostname
        } else {
            $base.hostname
        }
    )
    let swap = (
        if "swap" in $p {
            $p | get swap | into string
        } else {
            ""
        }
    )
    let user = (
        if "user" in $p {
            $p | get user
        } else {
            $base.user
        }
    )
    let disk = (
        if "disk" in $p {
            $p | get disk
        } else {
            ""
        }
    )
    settings-from $host $swap $user $disk $base | merge {skip: (skip-set)}
}

def check-all [s: record] {
    let ctx = (make-ctx $s)
    try {
        mkdir (log-dir)
        $ctx | to nuon | save -f (ctx-cache)
        glob (log-dir | path join "plan-*.nuon") | each {|f| rm $f }
    } catch { null }
    # dep-aware single pass in topo order: a task whose prerequisites are
    # not done skips its check entirely (it would fail on unmet
    # preconditions anyway — on a fresh ISO this skips ~25 of 40 checks).
    # results land in a map; rows come back in registry order for display.
    let skipset = (skip-set)
    mut res = {}
    for id in (topo-ids) {
        let miss = (tools-missing $id)
        let r = (if not ($miss | is-empty) {
            st "todo" $"missing tools: ($miss | str join ', ')"
        } else {
            let undone = (depends-on $id | where {|d|
                not (($d in $res) and (($res | get $d).status == "done"))
            })
            if not ($undone | is-empty) {
                st "blocked" $"needs: ($undone | str join ', ')"
            } else {
                try {
                    do (find-task $id).check $ctx
                } catch {|e|
                    st "partial" $"check failed: ($e.msg | str substring 0..60)"
                }
            }
        })
        let r2 = (if ($id in $skipset) and ($r.status != "done") {
            st "skipped" $r.detail
        } else {
            $r
        })
        $res = ($res | insert $id $r2)
    }
    let results = $res
    let rows = (tasks | each {|t|
        let r = $results | get $t.id
        let row = {
            id: $t.id
            group: $t.group
            task: $t.task
            kind: $t.kind
            prio: (prio-of $t.id (in-iso))
            does: $t.does
            hint: $t.hint
            state: $r.status
            detail: $r.detail
            running: (is-running $t.id)
            last: (read-file (done-file $t.id))
        }
        # the tui table splits width EVENLY across columns and has no size
        # control, so the flag rides inside the task string and the table
        # shows a single column (full record survives submit — verified)
        $row | update task $"((status-cell $row))($t.prio? | default '') ($t.task)"
    })
    $rows
}

def find-task [id: string] {
    tasks | where {|t| $t.id == $id } | get 0?
}

# ---------- plan: describe + execute ----------

def describe-step [step: record] {
    if (not ($step.as? | is-empty)) and (not ($step.ch? | is-empty)) {
        if (in-iso) {
            $"  as ($step.as) in chroot: ($step.ch)"
        } else {
            $"  as ($step.as): ($step.ch)"
        }
    } else if not ($step.as? | is-empty) {
        $"  as ($step.as): ($step.sh)"
    } else if not ($step.ch? | is-empty) {
        $"  chroot $ ($step.ch)"
    } else if not ($step.sh? | is-empty) {
        $"  $ ($step.sh)"
    } else if not ($step.write? | is-empty) {
        let n = $step.content | lines | length
        $"  write ($step.write) — ($n) lines"
    } else {
        $"  append ($step.append) unless /($step.unless)/"
    }
}

# legacy-shaped helper: plan text from settings — thin wrapper over
# plan-lines-ctx for the card/confirm/CLI call sites
def plan-lines [t: record, s: record] {
    plan-lines-ctx $t (make-ctx $s)
}

def plan-lines-ctx [t: record, ctx: record] {
    let steps = (do $t.plan $ctx)
    if ($steps | is-empty) {
        ["  (nothing to do — already as intended)"]
    } else {
        $steps | each {|step| describe-step $step }
    }
}

# last line of defense for the preview pane: whatever still throws
# renders as a card line naming the culprit, instead of the plugin's
# bare "preview error: ..." — failures stay diagnosable on the spot
def task-info [row: record] {
    try {
        task-info-inner $row
    } catch {|e|
        [
            $"($row.id? | default '?') — preview failed"
            $"($e.msg | str substring 0..80)"
        ]
    }
}

def task-info-inner [row: record] {

    # hot path: the TUI preview re-renders this on every cursor move.
    # The warm path below reads two small files and builds strings —
    # no registry rebuild (find-task→tasks ≈ 46 ms), no pacman probes.
    mut out = [
        $"($row.task? | default ($row.id? | default '?'))"
        $"kind: ($row.kind? | default '?')   state: ($row.state? | default '?')   prio: ($row.prio? | default '?')   ($row.detail? | default '')"
        ""
        $"apply does: ($row.does? | default '')"
    ]
    if not (($row.hint? | default "") | is-empty) {
        let hand = $row.hint? | default "" | lines | each {|l| $"  ($l)" }
        $out = ($out ++ ["" "by hand:"] ++ $hand)
    }
    if ($row.kind? | default "") == "apply" and (($row.state? | default "") != "done") {
        let miss = tools-missing ($row.id? | default "")
        if not ($miss | is-empty) {
            $out = (
                $out ++ ["" $"not planned — missing tools: ($miss | str join ', ')"]
            )
        } else {
            # plan text is cached per task; the next check-all pass clears
            # these files, so changed settings / a finished task re-plan
            let pf = log-dir | path join $"plan-($row.id).nuon"
            let lines = (try {
                open $pf
            } catch {
                # cold path — pays the registry rebuild once per task per pass
                let t = find-task ($row.id? | default "")
                if ($t | is-empty) {
                    []
                } else {
                    let ls = (plan-lines-ctx $t (ctx-cached))
                    try { $ls | to nuon | save -f $pf } catch { null }
                    $ls
                }
            })
            $out = ($out ++ ["" "plan:"] ++ $lines)
        }
    }
    if not (($row.last? | default "") | is-empty) {
        $out = ($out ++ ["" $"last run: exit ($row.last? | default '')"])
    }
    $out | str join "\n"
}

def log-lines [id: string] {

    # the log pane re-runs this on every cursor move — a long queue log
    # (pacman output) must not be parsed whole per scroll step
    if ($id | is-empty) {
        ""
    } else {
        file-lines (log-file $id) | last 500
    }
}

# ---------- one-shot plan editing (wizard `e`, CLI `run --edit`) ----------
def has-tty [] {
    (q [sh -c "test -t 0 && echo 1"] | str trim) == "1"
}

# open $EDITOR on the rendered plan text; empty file content = abort
def edit-text [text: string] {
    let ed = $env.EDITOR? | default "vi"
    let f = (mktemp -t alx-plan.XXXXXX)
    $text | save -f $f
    if ($text | str trim | is-empty) {
        "\n" | save -f $f
    }
    ^sh -c $"($ed) '($f)' < /dev/tty > /dev/tty"
    let out = (open --raw $f)
    rm -f $f
    $out
}

# render -> editor -> parse; returns {ok, steps?, text?, err?} — never runs
def edit-steps [t: record, s: record] {
    let txt = (render-plan $t $s)
    let new = (edit-text $txt)
    if (($new | str trim) | is-empty) {
        {ok: false, err: "edit kosong — batal"}
    } else {
        let p = (parse-plan $new)
        if not $p.ok {
            {ok: false, err: $p.err}
        } else {
            {ok: true, steps: $p.steps, text: $new}
        }
    }
}

# wizard runner: special per-task prompts (parity with the TUI dialogs),
# then run in-process. Returns {ok, code, s} — ok=false = refused before run.
def fstab-keep-wizard [s: record] {
    let src = if ("/run/alx/fstab.all" | path exists) { "/run/alx/fstab.all" } else { "/mnt/etc/fstab" }
    if not ($src | path exists) {
        print $"alx: ($src) tidak ada — fstab pakai keep default"
        {ok: true, s: $s}
    } else {
        let mounts = (
            open --raw $src
            | lines
            | where {|l| not (($l | str trim) | is-empty) and not ($l | str starts-with "#") }
            | enumerate
        )
        print "mount berikut bisa dipertahankan:"
        for m in $mounts {
            let mp = (
                $m.item
                | split row " "
                | where {|p| not ($p | is-empty)}
                | get 1?
                | default "?"
            )
            print $"  (($m.index + 1))) ($mp)"
        }
        let keepans = (
            input "indeks yang dipertahankan, pisah koma (kosong = default): "
            | str trim
        )
        if ($keepans | is-empty) {
            {ok: true, s: $s}
        } else {
            let picks = ($keepans | split row "," | each {|i|
                let n = try { ($i | str trim | into int) } catch { -1 }
                if $n < 1 { null } else { $mounts | where index == ($n - 1) | get 0.item? | default null }
            } | where {|x| $x != null } | each {|line|
                $line | split row " " | where {|p| not ($p | is-empty)} | get 1? | default null
            } | where {|x| $x != null } | uniq)
            if ($picks | is-empty) {
                print "alx: tidak ada indeks valid — pakai keep default"
                {ok: true, s: $s}
            } else {
                $picks | to nuon | save -f "/run/alx/fstab-keep.nuon"
                print $"alx: keep ($picks | str join ', ')"
                {ok: true, s: $s}
            }
        }
    }
}

def wizard-special [id: string, s: record] {
    if $id == "iso.disk" {
        print $"alx: wipe disk '($s.disk)' — ketik ulang namanya untuk konfirmasi:"
        let typed = input "> " | str trim
        if $typed != $s.disk {
            print $"alx: konfirmasi '($typed)' != '($s.disk)' — tidak ada yang dijalankan"
            {ok: false, s: $s}
        } else {
            {ok: true, s: $s}
        }
    } else if $id == "iso.passwd" or $id == "iso.sshd" {
        let ok = (collect-passwords [$id] $s.user)
        {ok: $ok, s: $s}
    } else if $id == "iso.fstab" {
        fstab-keep-wizard $s
    } else {
        {ok: true, s: $s}
    }
}

def wizard-run-one [id: string, s: record] {
    let sp = (wizard-special $id $s)
    if not $sp.ok {
        {ok: false, code: -1, s: $sp.s}
    } else {
        let t0 = (date now)
        let code = (run-impl $id $sp.s [] --stay)
        let d = ((date now) - $t0)
        if $code == 0 {
            print $"✓ ($id) — ($d) · log ((log-file $id))"
        } else {
            print $"✗ ($id) — exit ($code) · log ((log-file $id))"
        }
        {ok: true, code: $code, s: $sp.s}
    }
}

# the linear wizard: propose the frontier task, act on single keys
def next-impl [] {
    if not (has-tty) {
        print "alx: 'next' butuh terminal interaktif."
        print "     lihat state: alx list --state todo · jalankan satu task: alx run <id> key=value"
        exit 2
    }
    mut s = (settings-load)
    mut auto = false
    loop {
        let rows = (check-all $s)
        let skipset = (skip-set)
        let one = (
            $rows
            | where {|r| $r.id not-in $skipset and ($r.state == "todo" or $r.state == "partial") }
            | get 0?
        )
        if ($one | is-empty) {
            let ndone = $rows | where state == "done" | length
            let nskip = $skipset | length
            let nrest = (
                $rows
                | where {|r| ($r.state == "todo" or $r.state == "partial") and $r.id not-in $skipset }
                | length
            )
            let nblk = $rows | where state == "blocked" | length
            print "── tidak ada lagi task yang diusulkan"
            print $"   done ($ndone) · skip ($nskip) · sisa ($nrest) · blocked ($nblk)"
            if $ndone > 0 {
                print "   detail tiap task: alx list · yang di-skip: alx reset-skip <id>|all"
            }
            break
        }
        if not $auto {
            let full = (find-task $one.id)
            print ""
            print $"── next: ($one.id) — ($full.task?)"
            print $"   ($full.does? | default '')"
            print $"   state ($one.state) ($"($one.detail? | default '')" | str trim | if ($in | is-empty) {''} else {'· ' + $in})"
            print "   y jalankan · e edit plan · v lihat plan · s skip · a jalankan semua sisa · q keluar"
            let k = (input listen)
            let kn = $k.code? | default ""
            if $kn == "q" or ($k.key_type? | default "") == "esc" {
                break
            } else if $kn == "a" {
                $auto = true
                continue
            } else if $kn == "s" {
                let ns = (
                    $s
                    | merge {skip: (($s.skip? | default [] | append $one.id) | uniq)}
                )
                prefs-save-settings $ns
                $s = $ns
                print $"alx: ($one.id) di-skip — buka lagi: alx reset-skip ($one.id)"
                continue
            } else if $kn == "v" {
                print ""
                print (render-plan $full $s)
                continue
            } else if $kn == "e" {
                let e = (edit-steps $full $s)
                if not $e.ok {
                    print $"alx: ($e.err)"
                    continue
                }
                print "--- plan hasil edit:"
                print $e.text
                let ok = input "jalankan hasil edit? [y/N] " | str trim
                if $ok == "y" {
                    let r = (wizard-run-one-steps $one.id $s $e.steps)
                    $s = $r.s
                    if $r.code != 0 {
                        print "alx: berhenti di kegagalan pertama — perbaiki, lalu panggil lagi (resume dari marker)."
                        break
                    }
                }
                continue
            } else if $kn != "y" {
                continue
            }
        }
        let r = (wizard-run-one $one.id $s)
        $s = $r.s
        if not $r.ok {
            continue
        }
        if $r.code != 0 {
            print "alx: berhenti di kegagalan pertama — perbaiki, lalu panggil lagi (resume dari marker)."
            break
        }
    }
}

# like wizard-run-one but with edited steps (e path)
def wizard-run-one-steps [id: string, s: record, steps: list<any>] {
    let t0 = (date now)
    let code = (run-impl $id $s $steps --stay)
    let d = ((date now) - $t0)
    if $code == 0 {
        print $"✓ ($id) — ($d) · log ((log-file $id))"
    } else {
        print $"✗ ($id) — exit ($code) · log ((log-file $id))"
    }
    {ok: true, code: $code, s: $s}
}

# The edit contract (one-shot, never persisted): render the task's plan as
# shell lines; whatever the user saves REPLACES the plan for this run only.
# Directive comments carry the structured attrs:
#   ## as <user>            run the following line(s) as that user
#   ## chroot               run the following line(s) inside the target chroot
#   ## write <path>         write file; content = following `| ` lines
#   ## append <path>        append to file; optional `## unless <pattern>` guard
# A directive stays in force until the next directive. Plain lines run via
# sh -c. Saving empty text aborts (checked by the callers).

# plan records -> editable text
def render-plan [t: record, s: record] {
    let ctx = (make-ctx $s)
    mut out = ""
    for step in (do $t.plan $ctx) {
        if not ($step.as? | is-empty) {
            $out = $out ++ $"\n## as ($step.as)"
        }
        if not ($step.ch? | is-empty) {
            $out = $out ++ $"\n## chroot\n($step.ch)"
        } else if not ($step.sh? | is-empty) {
            $out = $out ++ $"\n($step.sh)"
        } else if not ($step.write? | is-empty) {
            $out = $out ++ $"\n## write ($step.write)"
            for l in $step.content {
                $out = $out ++ $"\n| ($l)"
            }
        } else if not ($step.append? | is-empty) {
            $out = $out ++ $"\n## append ($step.append)"
            if not ($step.unless? | is-empty) {
                $out = $out ++ $"\n## unless ($step.unless)"
            }
            for l in $step.content {
                $out = $out ++ $"\n| ($l)"
            }
        }
    }
    $out | str trim
}

# editable text -> plan records (same shapes exec-plan consumes)
def parse-plan [text: string] {
    mut steps = []
    mut as_user = ""
    mut in_ch = false
    mut file = "" # pending write/append target
    mut mode = "" # "write" | "append"
    mut content = []
    mut unless = ""
    mut err = ""
    for line in ($text | lines) {
        let l = $line | str trim
        if ($l | str starts-with "## ") {
            let d = $l | str substring 3..
            let w = $d | split row " " | first
            let rest = $d | str substring (($w | str length) + 1)..
            if $w == "as" {
                if not ($file | is-empty) {
                    $steps = (
                        $steps ++ [
                            {
                                ($mode): $file
                                content: $content
                                unless: $unless
                            }
                        ]
                    )
                    $file = ""
                    $mode = ""
                    $content = []
                    $unless = ""
                }
                $as_user = $rest
                $in_ch = false
            } else if $w == "chroot" {
                if not ($file | is-empty) {
                    $steps = (
                        $steps ++ [
                            {
                                ($mode): $file
                                content: $content
                                unless: $unless
                            }
                        ]
                    )
                    $file = ""
                    $mode = ""
                    $content = []
                    $unless = ""
                }
                $in_ch = true
            } else if $w == "write" or $w == "append" {
                if not ($file | is-empty) {
                    $steps = (
                        $steps ++ [
                            {
                                ($mode): $file
                                content: $content
                                unless: $unless
                            }
                        ]
                    )
                }
                $file = $rest
                $mode = $w
                $content = []
                $unless = ""
            } else if $w == "unless" {
                $unless = $rest
            } else {
                $err = $"unknown directive: ($l)"
                break
            }
        } else if ($l | is-empty) {
            continue
        } else if ($l | str starts-with "| ") {
            if ($file | is-empty) {
                $err = $"content line outside write/append: ($l)"
                break
            }
            $content = ($content ++ [
                ($l | str substring 2..)
            ])
        } else {
            if not ($file | is-empty) {
                $steps = ($steps ++ [
                    {
                        ($mode): $file
                        content: $content
                        unless: $unless
                    }
                ])
                $file = ""
                $mode = ""
                $content = []
                $unless = ""
            }
            if $in_ch and (not ($as_user | is-empty)) {
                $steps = ($steps ++ [
                    {as: $as_user, ch: $l}
                ])
            } else if $in_ch {
                $steps = ($steps ++ [
                    {ch: $l}
                ])
            } else if not ($as_user | is-empty) {
                $steps = ($steps ++ [
                    {as: $as_user, sh: $l}
                ])
            } else {
                $steps = ($steps ++ [
                    {sh: $l}
                ])
            }
        }
    }
    if not ($file | is-empty) {
        $steps = ($steps ++ [
            {
                ($mode): $file
                content: $content
                unless: $unless
            }
        ])
    }
    if not ($err | is-empty) {
        {ok: false, err: $err}
    } else {
        {ok: true, steps: $steps}
    }
}

def exec-plan [t: record, s: record] {

    # one step failing stops the plan; the exit code lands in <id>.done
    # ALX_DRY=1 records command steps to ALX_DRY_LOG instead of running
    # them (write/append still happen so tests can inspect real results)
    let ctx = (make-ctx $s)
    let dry = ($env.ALX_DRY? | default "") == "1"
    let drylog = $env.ALX_DRY_LOG? | default ""
    mut code = 0
    for step in (do $t.plan $ctx) {
        let r = if (not ($step.as? | is-empty)) and (not ($step.ch? | is-empty)) {
            if (in-iso) {
                print $"as ($step.as) in chroot: ($step.ch)"
                if $dry {
                    record-dry $drylog $"arch-chroot /mnt runuser -u ($step.as) sh -c ($step.ch)"
                } else {
                    (
                        ^arch-chroot /mnt runuser -u $step.as -- env HOME=$"/home/($step.as)" sh -c $step.ch
                        | complete
                    )
                }
            } else {
                print $"as ($step.as): ($step.ch)"
                if $dry {
                    record-dry $drylog $"sudo -H -u ($step.as) sh -c ($step.ch)"
                } else {
                    (^sudo -H -u $step.as sh -c $step.ch | complete)
                }
            }
        } else if not ($step.as? | is-empty) {
            print $"as ($step.as): ($step.sh)"
            if $dry {
                record-dry $drylog $"as ($step.as) sh -c ($step.sh)"
            } else {
                (^sudo -H -u $step.as sh -c $step.sh | complete)
            }
        } else if not ($step.ch? | is-empty) {
            if (in-iso) {
                print $"chroot $ ($step.ch)"
                if $dry {
                    record-dry $drylog $"arch-chroot /mnt sh -c ($step.ch)"
                } else {
                    (^arch-chroot /mnt sh -c $step.ch | complete)
                }
            } else {
                print $"$ ($step.ch)"
                if $dry {
                    record-dry $drylog $"sh -c ($step.ch)"
                } else {
                    (^sh -c $step.ch | complete)
                }
            }
        } else if not ($step.sh? | is-empty) {
            print $"$ ($step.sh)"
            if $dry {
                record-dry $drylog $"sh -c ($step.sh)"
            } else {
                (^sh -c $step.sh | complete)
            }
        } else if not ($step.write? | is-empty) {
            print $"write ($step.write)"
            # write/append always happen: they are the safe, file-scoped ops;
            # dry mode only replaces command execution (tests rely on this)
            mkdir ($step.write | path dirname)
            $step.content | save -f $step.write
            record-dry $drylog $"write ($step.write)"
            {exit_code: 0, stdout: "", stderr: ""}
        } else {
            print $"append ($step.append)"
            let cur = (
                if ($step.append | path exists) { open --raw $step.append } else { "" }
            )
            let skip = (
                if ($step.unless? | is-empty) {
                    false
                } else {
                    ($cur | lines | any {|l| $l =~ $step.unless })
                }
            )
            if $skip {
                print "  skip: unless pattern already present"
            } else {
                ($cur + $step.content) | save -f $step.append
            }
            record-dry $drylog $"append ($step.append) unless ($step.unless? | default '')"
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
            let where = (
                $step.sh?
                | default (
                    $step.ch?
                    | default ($step.write? | default $step.append? | default "")
                )
            )
            print $"FAILED — exit ($code) at: ($where)"
            break
        }
    }
    $code
}

# ---------- TUI ----------

def is-rows [v] {
    ($v | describe) =~ "^(table|list)"
}

# the first not-done, not-running, not-blocked task in execution order —
# shown in the footer and jumped to with n
def next-id [rows: list<any>] {
    let cand = (
        $rows
        | where {|r| (($r.state? | default "") != "done") and (not ($r.running? | default false)) and ((missing-deps $r.id $rows) | is-empty) }
    )
    if ($cand | is-empty) {
        ""
    } else {
        $cand | get 0.id
    }
}

def summary [rows: list<any>] {
    let total = $rows | length
    let done = $rows | where state == "done" | length
    let run = $rows | where running == true | length
    let tail = if $run > 0 { $" · ($run) running" } else { "" }
    let nxt = (next-id $rows)
    let nxtx = if ($nxt | is-empty) { "" } else { $" · next: ($nxt)" }
    $"($done)/($total) done · ($total - $done) left($tail)($nxtx)   b: next · enter: details · x: run checked · space: pick · r: recheck · /: filter · q: quit"
}

def build [rows: list<any>, s: record] {
    let boxes = (if (in-iso) {
        [
            (tui textbox --id host --title "hostname" --value $s.hostname)
            (tui textbox --id swap --title "swap GiB" --value ($s.swap | into string))
            (tui textbox --id user --title "user" --value $s.user)
            (tui textbox --id disk --title "disk to WIPE" --value $s.disk)
        ]
    } else {
        [
            (tui textbox --id host --title "hostname" --value $s.hostname)
            (tui textbox --id swap --title "swap GiB" --value ($s.swap | into string))
            (tui textbox --id user --title "user" --value $s.user)
        ]
    })
    let cols = (if (in-iso) {
        [1fr 1fr 1fr 1fr]
    } else {
        [1fr 1fr 1fr]
    })
    $rows
    | tui split --vertical --sizes [3 1fr] [
        (tui split --sizes $cols $boxes)
        (tui split --sizes [66 1fr] [
            (tui table --id tasks --title "✓ done · ◐ part · ✗ todo · » run · prio digit: 1 gate 2 core 3 boot 4 extra 5 last" --multi --columns [task] --focus)
            (tui split --vertical --sizes [1fr 12] [
                (tui preview --id info --title "task" --from tasks {|row| task-info $row })
                (tui log --id outlog --title "output" --max-lines 500 --from tasks {|row| log-lines $row.id })
            ])
        ])
    ]
    | tui search --id q --bind / --title "filter"
    | tui bind q {|_| {action: quit} }
    | tui bind q {|_| {action: quit} }
    | tui bind x {|state|
        # x = run: the checked rows, else the highlighted one.
        # (bare enter = details is handled by the table's own submit in
        # tui-main — the focused table's submit overrides bind actions)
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
    | tui bind b {|state|
        # submit the NEXT task's row — tui run only understands
        # submit/quit, and the single-row submit path opens details
        let rows2 = (try { open (rows-cache) } catch { [] })
        let nxt = (next-id $rows2)
        if ($nxt | is-empty) {
            null
        } else {
            {action: submit, selected: ($rows2 | where id == $nxt)}
        }
    }
}
def rows-for [s: record] {
    check-all $s
}

# refresh-hook body while a queue runs: sync the cheap runtime markers
# (» run, done-file) from the cache and re-check ONLY the row that just
# finished — a full check-all here costs ~740 ms of probes per tick,
# which is what made the TUI burn 20-30% CPU while tasks ran
def rows-lite [] {
    let rows = (try { open (rows-cache) } catch { return [] })
    let qalive = (queue-alive)
    let rows2 = (if $qalive {
        let ctx = (ctx-cached)
        $rows | each {|row|
            if $row.running and not (is-running $row.id) {
                # finished since the last tick — one real check, once
                let t = (find-task $row.id)
                let r = (try {
                    do $t.check $ctx
                } catch {|e|
                    st "partial" $"check failed: ($e.msg | str substring 0..60)"
                })
                let row2 = ($row
                    | update running false
                    | update state $r.status
                    | update detail $r.detail
                    | update last (read-file (done-file $row.id)))
                $row2 | update task $"((status-cell $row2))($row.prio) ($t.task)"
            } else {
                $row | update running (is-running $row.id)
            }
        }
    } else {
        # no queue process alive — "» run" markers are stale leftovers
        # from a killed session; sweep the flags, re-check nothing
        $rows | each {|row| $row | update running false }
    })
    rows-cache-write $rows2
    $rows2
}

# the mount layout iso.mount + iso.cache will produce, and whether each line
# belongs in the target fstab by default (binds are runtime-only)
def fstab-rows [] {
    [
        {
            target: "/"
            src: "UUID root · subvol=@"
            fs: "btrfs"
            keep: true
        }
        {
            target: "/home"
            src: "UUID root · subvol=@home"
            fs: "btrfs"
            keep: true
        }
        {
            target: "/db"
            src: "UUID root · subvol=@db (nocow)"
            fs: "btrfs"
            keep: true
        }
        {
            target: "/var/log"
            src: "UUID root · subvol=@log"
            fs: "btrfs"
            keep: true
        }
        {
            target: "/.snapshots"
            src: "UUID root · subvol=@snapshots"
            fs: "btrfs"
            keep: true
        }
        {
            target: "/swap/swapfile"
            src: "subvol=@swap/swapfile"
            fs: "swap"
            keep: true
        }
        {
            target: "/boot"
            src: "UUID ESP (vfat)"
            fs: "vfat"
            keep: true
        }
        {
            target: "/g"
            src: "UUID root · subvol=@g"
            fs: "btrfs"
            keep: true
        }
        {
            target: "/m"
            src: "UUID root · subvol=@m"
            fs: "btrfs"
            keep: true
        }
        {
            target: "/o"
            src: "UUID root · subvol=@o"
            fs: "btrfs"
            keep: true
        }
        {
            target: "/c"
            src: "UUID root · subvol=@c"
            fs: "btrfs"
            keep: true
        }
        {
            target: "/x"
            src: "UUID root · subvol=@x"
            fs: "btrfs"
            keep: true
        }
        {
            target: "/z"
            src: "UUID root · subvol=@z"
            fs: "btrfs"
            keep: true
        }
        {
            target: "/n"
            src: "SSD bind (iso.cache, runtime)"
            fs: "ext4"
            keep: false
        }
        {
            target: "/var/cache/pacman/pkg"
            src: "SSD bind (iso.cache, runtime)"
            fs: "ext4"
            keep: false
        }
        {
            target: "/var/lib/pacman/sync"
            src: "SSD bind (iso.cache, runtime)"
            fs: "ext4"
            keep: false
        }
    ]
}

# pre-launch pick of which mounts land in /mnt/etc/fstab; the selection is
# saved to /run/alx/fstab-keep.nuon and iso.fstab filters genfstab output by it
# pre-TUI disk picker (ISO): the riskiest setting asked up front, not
# buried in an empty textbox; picking prefills the DISK field, skipping
# keeps it editable there. Default dialog-enter submits the highlighted row.
# the picker's selected: a single (non-multi) table submits the row RECORD,
# a multi table submits a list of rows — handle both, return the dev or ""
def pick-dev [pick: record] {
    let sel = $pick.selected? | default ""
    if ($sel | is-empty) {
        ""
    } else if ($sel | describe | str starts-with "record") {
        $sel.dev? | default ""
    } else {
        $sel | first | get dev? | default ""
    }
}

def disk-tui [] {
    disk-choices
    | tui split --sizes [1fr] [
        (
            tui table --id disks --title "disk to WIPE — arrows move, enter picks" --columns [dev size model note]
        )
    ]
    | tui label --status "enter: pick the highlighted disk · s: skip and type it in the TUI"
    | tui bind s {|_| {action: quit} }
    | tui bind q {|_| {action: quit} }
    | tui run --dialog --size [100 14]
}

def mounts-tui [] {

    # remember the last selection: prefs.keep-mounts pre-checks the rows
    let keep = (pref (prefs-load) "keep-mounts" [])
    let rows = (if ($keep | is-empty) {
        fstab-rows
    } else {
        fstab-rows | each {|r| $r | update keep ($r.target in $keep) }
    })
    $rows
    | tui split --sizes [1fr] [
        (
            tui table --id mounts --multi --columns [target src fs] --title "mounts kept in fstab — space toggles, enter accepts"
        )
    ]
    | tui label --status "space toggles · enter accepts the checked rows (empty = defaults) · q: defaults, continue"
    | tui bind q {|_| {action: quit} }
    | tui bind enter {|state|
        {action: submit, selected: ($state.values.mounts.checked)}
    }
    | tui run --dialog --size [100 24]
}

# the fstab keep flow: show the picker (prefilled from prefs), write the
# keep file, remember the selection in prefs; empty selection = defaults
def fstab-keep-flow [] {
    rm -f /run/alx/fstab-keep.nuon
    let m = (mounts-tui)
    let raw = $m.selected? | default []
    let sel = (if (($raw | describe) | str starts-with "list") {
        $raw | where {|x| not ($x.target? | is-empty) } | get target
    } else {
        []
    })
    let keep = (if ($sel | is-empty) {
        pref (prefs-load) "keep-mounts" []
    } else {
        $sel
    })
    let keep = (if ($keep | is-empty) {
        fstab-default-keep
    } else {
        $keep
    })
    mkdir /run/alx
    $keep | each {|t| $'"($t)"' } | str join "\n" | save -f /run/alx/fstab-keep.nuon
    prefs-save ((prefs-load) | upsert keep-mounts $keep)
    $keep
}

# enter on a task row: its details, plan preview, and a small form where a
# task has editable options (keymap, extra locales, disk confirmation).
# enter applies the form values, then runs the task; q goes back. The
# body is a task card: what/why, prerequisite live states, the plan.
# The card renders through preview (textbox is single-line only), fed by
# a 1-row sliver table; form textboxes sit under the card.
# in-TUI refusal: the gate messages used to print to the hidden stdout
# under the fullscreen TUI — enter looked like it did nothing while the
# reason was invisible. Show it as a small dialog instead, and keep a
# copy on disk for post-mortem (nu alx.nu list + /tmp/alx/refusals.log).
def refuse-tui [lines: list<string>] {
    try {
        mkdir (log-dir)
        ($lines | str join "\n") | save --append (log-dir | path join "refusals.log")
    } catch { null }
    let msg = $lines | str join "\n"
    [
        {txt: $msg}
    ]
    | tui split --vertical --sizes [1 1fr] [
        (tui table --id src --columns [txt])
        (tui preview --id card --from src {|r| $r.txt })
    ]
    | tui label --status "nothing ran · enter/q: back to the list"
    | tui bind q {|_| {action: quit} }
    | tui bind enter {|_| {action: submit, selected: []} }
    | tui run --dialog --size [90 16]
    | ignore
}

def details-tui [row: record, s: record, rows: list<any>] {
    let fields = (form-fields $row $s)
    let n = $fields | length
    # one sliver row feeds the card preview; each textbox gets ~3 rows
    let sizes = [1 1fr] ++ (0..<$n | each {|_| "3" })
    let boxes = ($fields | enumerate | each {|e|
        if $e.index == 0 {
            tui textbox --id $e.item.id --title $e.item.title --value $e.item.value --focus
        } else {
            tui textbox --id $e.item.id --title $e.item.title --value $e.item.value
        }
    })
    mut status = "enter: apply values + run this task · q: back"
    let blocked = missing-deps ($row.id? | default "") $rows
    if not ($blocked | is-empty) {
        $status = $"blocked — needs: ($blocked | str join ', ') · enter explains · q: back"
    }
    [$row]
    | tui split --vertical --sizes $sizes ([
        (tui table --id src --columns [st])
        (tui preview --id card --from src {|r| task-card $r $s $rows })
    ] ++ $boxes)
    | tui label --status $status
    | tui bind q {|_| {action: quit} }
    | tui bind enter {|_| {action: submit, selected: []} }
    | tui run --dialog --size [110 32]
}

# form values back into settings + prefs; returns the updated settings
# and the typed iso.disk confirmation (empty when not wiping)
# the ONE place a form value becomes settings + prefs — the TUI details
# dialog and the CLI's key=value args both funnel through this, so both
# surfaces write identical prefs keys by construction. Returns {s, p}.
def set-pref [
    field: string
    val: string
    s_in: record
    p_in: record
] {
    match $field {
        "hostname" => {
            {
                s: ($s_in | update hostname $val)
                p: ($p_in | upsert hostname $val)
            }
        }
        "swap" => {
            let n = (int-or $val $s_in.swap)
            {
                s: ($s_in | update swap $n)
                p: ($p_in | upsert swap $n)
            }
        }
        "user" => {
            {
                s: ($s_in | update user $val)
                p: ($p_in | upsert user $val)
            }
        }
        "timezone" => {
            {
                s: $s_in
                p: ($p_in | upsert timezone $val)
            }
        }
        "locales" => {
            let ls = $val | split row " " | where {|x| not ($x | is-empty) }
            {
                s: $s_in
                p: ($p_in | upsert extra-locales $ls)
            }
        }
        "keymap" => {
            {
                s: $s_in
                p: ($p_in | upsert keymap $val)
            }
        }
        "sudoers_mode" => {
            {
                s: $s_in
                p: ($p_in | upsert sudoers-mode $val)
            }
        }
        "firmware_pkgs" => {
            let ls = $val | split row " " | where {|x| not ($x | is-empty) }
            {
                s: $s_in
                p: ($p_in | upsert firmware-pkgs $ls)
            }
        }
        "pkgs" => {
            let ls = $val | split row " " | where {|x| not ($x | is-empty) }
            {
                s: $s_in
                p: ($p_in | upsert pkgs $ls)
            }
        }
        "reflector_args" => {
            {
                s: $s_in
                p: ($p_in | upsert reflector-args $val)
            }
        }
        _ => { {s: $s_in, p: $p_in} }
    }
}

def apply-form [row: record, d: record, s: record] {
    let v = $d.values? | default {}
    mut s2 = $s
    mut p = (prefs-load)
    for f in (form-fields $row $s) {
        let val = (
            $v
            | get $f.id?
            | default ""
            | str trim
        )
        let sp = (set-pref $f.id $val $s2 $p)
        $s2 = $sp.s
        $p = $sp.p
    }
    prefs-save $p
    let typed = (
        $v
        | get confirm?
        | default ""
        | str trim
        | str replace --regex "^/dev/" ""
    )
    {s: $s2, typed: $typed}
}

# the enter/n details flow: card + form, blocked guard, launch
def details-flow [one: record, s_in: record, rows: list<any>] {
    if $one.id == "iso.fstab" {
        # the form for fstab IS the mounts picker; launch-checked runs
        # the keep flow itself
        launch-checked ["iso.fstab"] $s_in ""
        return $s_in
    }
    let d = (details-tui $one $s_in $rows)
    if $d.action != "submit" {
        return $s_in
    }
    let a = (apply-form $one $d $s_in)
    let missing = (missing-deps $one.id $rows)
    if not ($missing | is-empty) {
        refuse-tui [$"($one.id) is blocked — run ($missing | str join ', ') first"]
        return $a.s
    }
    launch-checked [$one.id] $a.s $a.typed
    $a.s
}

def confirm-tui [picked: list<any>, s: record] {
    let items = $picked | each {|r| {id: $r.id, label: $r.task} }
    let wiping = $picked | any {|r| $r.id == "iso.disk" }
    let sizes = (if $wiping { [42 1fr 3] } else { [42 1fr] })
    mut foot = (if $wiping {
        $"type '($s.disk)' below, then enter · esc/q: cancel"
    } else {
        "enter: run all listed · esc/q: cancel"
    })
    if (needs-passwd ($picked | get id)) {
        $foot = $"($foot) · password prompts are hidden — type blind, enter"
    }
    mut ui = [
        (tui select --id pick --display label --title "run these?")
        (tui preview --id plan --title "plan" {|row|
            let t = (find-task $row.id)
            ([$"($row.label)"] ++ [""] ++ (plan-lines $t $s)) | str join "\n"
        })
    ]
    if $wiping {
        $ui = ($ui ++ [
            (tui textbox --id confirm --title "confirm: type the device name" --value "")
        ])
    }
    $items
    | tui split --sizes $sizes $ui
    | tui label --status $foot
    | tui run --dialog --size [100 30]
}

# hidden prompts before a queue that needs passwords; 0600 tmpfs, never logged
# true = passwords staged in the tmpfs pass-file · false = user aborted
# (an empty answer used to `exit 1` and take the whole TUI down with it)
def collect-passwords [ids: list<string>, user: string] {
    if not (needs-passwd $ids) {
        true
    } else {
        let need_user = $ids | any {|i| $i == "iso.passwd" }
        print ""
        let rp = input --suppress-output "root password: " | str trim
        let uok = ($rp | is-empty) == false
        if not $uok {
            false
        } else if $need_user {
            let up = input --suppress-output $"password for ($user): " | str trim
            if ($up | is-empty) {
                false
            } else {
                mkdir "/run/alx"
                $"root:($rp)\n($user):($up)\n" | save -f (pass-file)
                ^chmod 600 (pass-file)
                true
            }
        } else {
            mkdir "/run/alx"
            $"root:($rp)\n" | save -f (pass-file)
            ^chmod 600 (pass-file)
            true
        }
    }
}

# one detached process runs the picked ids in order, stopping at the first failure
def launch-seq [ids: list<string>, s: record] {
    mkdir (log-dir)
    let seqlog = (log-file "queue")
    rm --force $seqlog (done-file "queue")
    let idstr = $ids | str join ","
    # resolve the runner from THIS process, never PATH: on the ISO the
    # downloaded musl nu is not on PATH, and `setsid nu` used to die with
    # "sh: nu: not found" inside the seqlog — the TUI stayed silent
    let cmd = (
        "setsid '" + $nu.current-exe + "' '" + $SELF + "' --run-seq '" + $idstr + "' --hostname '" + $s.hostname + "' --swap " + ($s.swap | into string) + " --user '" + $s.user + "' --disk '" + $s.disk + "' > '" + $seqlog + "' 2>&1 < /dev/null &"
    )
    ^sh -c $cmd | ignore
}

# everything that happens between "picked" and "running": gates, disk
# safety (typed = the confirmation string; "" = skip the check), prefs
# persistence, fstab keep flow, passwords, sequential launch
def launch-checked [ids: list<string>, s: record, typed: string] {
    # blocked tasks refuse to run — name the first missing prerequisite.
    # every refusal surfaces as a dialog: the old prints went to the
    # hidden stdout under the fullscreen TUI and looked like "enter
    # does nothing"
    let rows = (check-all $s)
    for i in $ids {
        let missing = (missing-deps $i $rows)
        if not ($missing | is-empty) {
            refuse-tui [$"($i) is blocked — run ($missing | str join ', ') first"]
            return
        }
    }
    if (in-iso) {
        let bad = (gate-refusals)
        if not ($bad | is-empty) {
            let msgs = $bad | each {|l| $"gate: ($l)" }
            refuse-tui $msgs
            return
        }
    }
    let wiping = $ids | any {|i| $i == "iso.disk" }
    if $wiping {
        let dp = (disk-problems $s.disk)
        if not ($dp | is-empty) {
            refuse-tui [$"disk unsafe: ($dp | str join '; ')"]
            return
        }
        let want = $s.disk | str trim | str replace --regex "^/dev/" ""
        if $typed != $want {
            refuse-tui [$"confirmation '($typed)' != '($want)' — nothing ran"]
            return
        }
    }
    prefs-save-settings $s
    if "iso.fstab" in $ids {
        let keep = (fstab-keep-flow)
        print $"fstab keep: ($keep | str join ' ')"
    }
    let pok = (collect-passwords $ids $s.user)
    if not $pok {
        refuse-tui ["queue aborted — empty password"]
        return
    }
    launch-seq $ids $s
}

def tui-main [] {
    mut s = (default-settings)
    # ISO stage: ask for the target disk up front with a picker — an empty
    # "disk to WIPE" textbox was too easy to miss
    if (in-iso) and ($s.disk | is-empty) {
        let dev = (pick-dev (disk-tui))
        if not ($dev | is-empty) {
            $s = ($s | update disk $dev)
            prefs-save-settings $s
        }
    }
    # scaffold the prefs file so it can be edited between runs
    if not (prefs-path | path exists) {
        try {
            prefs-save ((prefs-load) | merge {
                hostname: $s.hostname
                swap: $s.swap
                user: $s.user
                disk: $s.disk
            })
        } catch {|_|

        }
    }
    mut rows = (rows-for $s)
    rows-cache-write $rows
    loop {
        let r = (build $rows $s | tui run --refresh 1sec {|_state|
            # cheap gate: the cache read is ~2 ms; rows-lite (one pgrep +
            # a sweep or one re-check) only runs while a queue is alive
            let cached = (try { open (rows-cache) } catch { [] })
            if ($cached | any {|row| $row.running? | default false }) {
                rows-lite
            } else if (any-running) and (queue-alive) {
                rows-lite
            } else {
                null
            }
        })
        if $r.action != "submit" {
            break
        }
        # a textbox's Enter hands back its text: adopt the settings and reopen
        if not (is-rows $r.selected) {
            $s = (settings-from-state $r)
            $rows = (rows-for $s)
            continue
        }
        let checked = $r.values.tasks?.checked? | default []
        let picked = $r.selected | where {|x| not ($x.id? | is-empty) }
        $s = (settings-from-state $r)
        if ($checked | is-empty) {
            # bare enter on the table = details of the highlighted row —
            # the focused table's own submit hands back the cursor row;
            # checking rows (space) flips enter into the run flow below
            let one = $r.values.tasks?.row? | default {}
            let one = (if ($one.id? | is-empty) {
                ($picked | get 0? | default {})
            } else {
                $one
            })
            if not ($one.id? | is-empty) {
                $s = (details-flow $one $s $rows)
            }
            $rows = (rows-for $s)
            continue
        }
        let ids = $checked | get id
        let c = (confirm-tui $checked $s)
        if $c.action == "submit" and not ($c.selected | is-empty) {
            let typed = (
                $c.values.confirm?
                | default ""
                | str trim
                | str replace --regex "^/dev/" ""
            )
            launch-checked $ids $s $typed
        }
        $rows = (rows-for $s)
    }
}

# --- CLI: structured, id-addressable surface -----------------------------
# script mode:   nu alx.nu list | nu alx.nu run <id> key=value ...
# module mode:   use /g/alx/alx.nu  →  alx list | alx task-run <id> | ...
# both write the same prefs as the TUI forms (set-pref), so a value set
# from the CLI shows up prefilled in the TUI dialog and vice versa.

def clean-label [s: string] {
    $s | str replace --regex "^[✓◐✗»]\\d*\\s*" ""
}

# five-state classification over one check-all pass; precedence:
# running > done > blocked > partial > todo. Stale running markers are
# swept when no queue process is alive (same rule as rows-lite).
def classify-rows [rows: table, qalive: bool] {
    $rows | each {|row|
        let run = ($row.running and $qalive)
        let blocked = (missing-deps $row.id $rows)
        let state = if $run {
            "running"
        } else if $row.state == "done" {
            "done"
        } else if $row.state == "skipped" {
            "skipped"
        } else if not ($blocked | is-empty) {
            "blocked"
        } else if $row.state == "partial" {
            "partial"
        } else {
            "todo"
        }
        $row | update state $state | update running $run | insert blocked $blocked
    }
}

def list-impl [
    s: record
    nuon: bool
    state_f: string
    group_f: string
] {
    let cls = (classify-rows (check-all $s) (queue-alive))
    let filtered = (if $state_f != "" {
        if not ($state_f in [running done blocked partial todo]) {
            error make {msg: $"unknown state '($state_f)' — running done blocked partial todo"}
        }
        $cls | where state == $state_f
    } else {
        $cls
    })
    let filtered = (if $group_f != "" {
        $filtered | where group == $group_f
    } else {
        $filtered
    })
    let out = ($filtered
        | update task {|r| clean-label $r.task }
        | select id group task kind prio state blocked detail running last)
    if $nuon {
        $out | to nuon
    } else {
        $out
    }
}

# key=value args: values keep "=" and spaces (split once on the first "=")
def kv-parse [rest: list<string>] {
    $rest | each {|i|
        let parts = $i | split row "="
        {key: ($parts | first), val: ($parts | skip 1 | str join "=")}
    }
}

def kv-apply [rest: list<string>, s_in: record] {
    let known = [
        hostname
        swap
        user
        disk
        timezone
        locales
        keymap
        sudoers_mode
        firmware_pkgs
        pkgs
        reflector_args
    ]
    mut s = $s_in
    mut p = (prefs-load)
    for kv in (kv-parse $rest) {
        # accept prefs-style hyphen names too: extra-locales == locales,
        # sudoers-mode == sudoers_mode, firmware-pkgs == firmware_pkgs
        let key = (
            $kv.key
            | str replace --all "-" "_"
            | str replace "extra_locales" "locales"
        )
        if not ($key in $known) {
            error make {
                msg: $"unknown setting '($kv.key)' — known: ($known | str join ' ')"
            }
        }
        if $key == "disk" {
            $s = ($s | update disk ($kv.val | str replace --regex "^/dev/" ""))
        } else {
            let sp = (set-pref $key $kv.val $s $p)
            $s = $sp.s
            $p = $sp.p
        }
    }
    prefs-save $p
    $s
}

# task-id completions for use-mode TAB (pure registry build — safe unrooted)
def task-id-comp [context: string] {
    tasks | each {|t|
        {value: $t.id, description: $"($t.kind): ($t.does | str substring 0..40)"}
    }
}

# iso.disk from the CLI demands the disk name retyped, like the TUI dialog
def iso-disk-guard [s: record, confirm: string] {
    let want = $s.disk | str replace --regex "^/dev/" ""
    if ($confirm | str trim) != $want {
        print $"iso.disk needs --confirm ($want) — type the disk name to confirm the wipe"
        exit 33
    }
    let dp = (disk-problems $s.disk)
    if not ($dp | is-empty) {
        print $"refusing iso.disk: ($dp | str join '; ')"
        exit 33
    }
}

def plan-impl [id: string, s: record] {
    let t = (find-task $id)
    if ($t | is-empty) {
        print $"unknown task '($id)' — ids: ((tasks | get id | str join ', '))"
        exit 1
    }
    print $"($t.id) — ($t.task)"
    print $"does: ($t.does)"
    plan-lines $t $s | each {|l| print $l }
}

def run-impl [
    id: string
    s: record
    steps: list<any> = []
    --stay
] {
    let t = (find-task $id)
    if ($t | is-empty) {
        print $"unknown task '($id)'"
        exit 1
    }
    # --stay: the wizard runs tasks in-process — return the code, don't exit
    # update+closure-capture breaks in 0.117 ("Can't convert to Closure");
    # merge with a literal closure works
    let plan_t = if ($steps | is-empty) {
        $t
    } else {
        $t | merge {plan: {|| $steps }}
    }
    if $id == "iso.disk" {
        let dp = (disk-problems $s.disk)
        if not ($dp | is-empty) {
            print $"refusing iso.disk: ($dp | str join '; ')"
            if $stay { return 33 }
            exit 33
        }
    }
    mkdir (log-dir)
    print $"== ($t.id): ($t.task)  [$((date now) | format date '%H:%M:%S')]"
    let code = (exec-plan $plan_t $s)
    print $"== done, exit ($code)"
    $code | into string | save -f (done-file $id)
    if $stay { $code } else { exit $code }
}

def seq-impl [ids: list<string>, s: record] {
    let known = (not ($ids | is-empty)) and (not ($ids | any {|i| (find-task $i) | is-empty }))
    if not $known {
        print $"unknown task id in queue '($ids | str join ',')' — ids: ((tasks | get id | str join ', '))"
        exit 1
    }
    if ($ids | any {|i| $i == "iso.disk" }) {
        let dp = (disk-problems $s.disk)
        if not ($dp | is-empty) {
            print $"refusing iso.disk: ($dp | str join '; ')"
            exit 33
        }
    }
    mkdir (log-dir)
    mut code = 0
    for i in $ids {
        let t = (find-task $i)
        rm --force (log-file $i) (done-file $i)
        "" | save -f (log-file $i) # log exists + no .done = "running" for the TUI
        print $"== ($i): ($t.task)  [$((date now) | format date '%H:%M:%S')]"
        let c = (exec-plan $t $s)
        $c | into string | save -f (done-file $i)
        print $"== done ($i), exit ($c)"
        $code = $c
        if $c != 0 {
            break
        }
    }
    rm --force (pass-file) # secrets never outlive the queue
    $code | into string | save -f (done-file "queue")
    exit $code
}

def check-impl [s: record] {

    # printed explicitly: a bare `return` swallows whatever the last pipeline produced
    rows-for $s | select id group task state detail | table --index=false | print
}

# split "seq a b k=v k2=v2" — ids never contain "=", kv args always do
def seq-from-rest [rest: list<string>, s_in: record] {
    let kvs = $rest | where {|i| $i =~ "=" }
    let ids = $rest | where {|i| not ($i =~ "=") }
    {
        ids: $ids
        s: (kv-apply $kvs $s_in)
    }
}

# private script-mode verbs — `nu alx.nu list` dispatches "main list"
def "main list" [--nuon, --state: string = "", --group: string = ""] {
    let out = (list-impl (default-settings) $nuon $state $group)
    # script mode: nothing auto-prints a subcommand's return value
    if $nuon {
        $out | print
    } else {
        $out | table --index=false | print
    }
}

def "main plan" [id: string@task-id-comp] {
    plan-impl $id (default-settings)
}

def "main run" [
    id: string@task-id-comp
    --confirm: string = ""
    --edit
    ...rest: string
] {
    let s = (kv-apply $rest (default-settings))
    if $id == "iso.disk" {
        iso-disk-guard $s $confirm
    }
    if $edit {
        run-edited-flow $id $s
    } else {
        run-impl $id $s
    }
}

def "main seq" [...rest: string] {
    let q = (seq-from-rest $rest (default-settings))
    seq-impl $q.ids $q.s
}

def "main check" [] {
    check-impl (default-settings)
}

# use-mode verbs — after `use /g/alx/alx.nu` these are alx list / alx plan
# / alx task-run / alx seq / alx check. ("main list" would register as
# "alx main list"; the top-level exports are the friendly names.)
export def list [--nuon, --state: string = "", --group: string = ""] {
    list-impl (default-settings) $nuon $state $group
}

export def plan [id: string@task-id-comp] {
    plan-impl $id (default-settings)
}

export def task-run [
    id: string@task-id-comp
    --confirm: string = ""
    --edit
    ...rest: string
] {
    let s = (kv-apply $rest (default-settings))
    if $id == "iso.disk" {
        iso-disk-guard $s $confirm
    }
    if $edit {
        run-edited-flow $id $s
    } else {
        run-impl $id $s
    }
}

export def seq [...rest: string] {
    let q = (seq-from-rest $rest (default-settings))
    seq-impl $q.ids $q.s
}

export def check [] {
    check-impl (default-settings)
}

export def next [] {
    next-impl
}

def "main next" [] {
    next-impl
}

def "main tui" [] {
    tui-guarded
}

def "main reset-skip" [id: string = ""] {
    if $id == "" {
        print "usage: alx reset-skip <id|all>"
    } else {
        reset-skip-impl $id
        print $"alx: skip dibuka — (($id))"
    }
}

# the TUI stays reachable and frozen — it just lost the default slot
def tui-guarded [] {
    if (root | is-empty) and ((int-or (q [id -u]) 1) != 0) {
        print "alx needs root:  sudo nu alx.nu tui   (or: nu alx.nu list --nuon)"
        exit 1
    }
    try {
        tui-main
    } catch {|e|
        print $"the TUI needs a real terminal. error: ($e.msg)"
        exit 1
    }
}

# CLI edited run: render -> $EDITOR -> parse -> confirm -> run once
def run-edited-flow [id: string, s: record] {
    if not (has-tty) {
        print "alx: --edit butuh terminal interaktif ($EDITOR)"
        exit 2
    }
    let t = (find-task $id)
    if ($t | is-empty) {
        print $"unknown task '($id)'"
        exit 1
    }
    let e = (edit-steps $t $s)
    if not $e.ok {
        print $"alx: ($e.err)"
        exit 1
    }
    print "--- plan hasil edit:"
    print $e.text
    let ok = input "jalankan hasil edit? [y/N] " | str trim
    if $ok != "y" {
        print "alx: batal"
        exit 0
    }
    run-impl $id $s $e.steps
}

export def tui [] {
    tui-guarded
}

export def reset-skip [id: string = ""] {
    if $id == "" {
        print "usage: alx reset-skip <id|all>"
    } else {
        reset-skip-impl $id
        print $"alx: skip dibuka — (($id))"
    }
}

export def main [
    --check,                 # one-shot status table, no TUI (legacy: = check)
    --plan: string = "",     # print what apply would do for one task id
    --run: string = "",      # internal: execute one task's plan (the TUI spawns this detached)
    --run-seq: string = "",  # internal: run ids in order, stop on first failure (one detached process)
    --hostname: string = "",
    --swap: int = -1,
    --user: string = "",
    --disk: string = ""
] {
    let base = (default-settings)
    let s = (
        settings-from (if $hostname == "" { $base.hostname } else { $hostname }) (
            if $swap < 0 {
                ""
            } else {
                $swap | into string
            }
        ) (if $user == "" { $base.user } else { $user }) $disk $base
    )
    if $plan != "" {
        plan-impl $plan $s
        return
    }
    if $run != "" {
        run-impl $run $s
        return
    }
    if $run_seq != "" {
        let ids = $run_seq | split row "," | where {|i| not ($i | is-empty) }
        seq-impl $ids $s
        return
    }
    if $check {
        check-impl $s
        return
    }
    if (root | is-empty) and ((int-or (q [id -u]) 1) != 0) {
        print "alx needs root:  sudo nu alx.nu   (or: nu alx.nu list --nuon)"
        exit 1
    }
    next-impl
}
