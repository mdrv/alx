# alx engine tests — pure helpers, the ISO plan bodies, the dry-run executor,
# and disk-problems against fake lsblk/findmnt binaries. Never touches the
# real system: file effects land in a throwaway ALX_ROOT fixture and command
# effects are recorded via ALX_DRY=1.
#
#   just test    (works from anywhere: fixtures are throwaway, no real paths touched)

# --- expect helper -----------------------------------------------------------
# failures are counted in the env so defs can bump the counter

# env mutations inside a def do NOT persist in nu — an env counter here
# would make the summary print ALL PASS unconditionally. Count failures
# in a temp file instead.
def fail-path [] {
    [$nu.temp-dir "alx-test-fails"] | path join
}

def expect [name: string, got, want] {
    if $got == $want {
        print $"✓ ($name)"
    } else {
        print $"✗ ($name): got ($got | to nuon), want ($want | to nuon)"
        "x" | save --append (fail-path)
    }
}

def fail-count [] {
    let f = fail-path
    if ($f | path exists) {
        open $f | lines | length
    } else {
        0
    }
}

# --- fixture scaffold ---------------------------------------------------------

let work = (mktemp -d)
let fx = ($work | path join "root") # ALX_ROOT: write/append/sp land here
let bin = ($work | path join "bin") # fake lsblk/findmnt live here
mkdir $fx $bin

# fake lsblk: canned output keyed by the requested device basename ($4 = the dev)
"#!/bin/sh
# canned lsblk for the alx test-suite
if [ \"$1\" = \"--json\" ]; then
  echo '{\"blockdevices\":[{\"name\":\"/dev/okdisk\",\"size\":\"100G\",\"type\":\"disk\",\"model\":\"Nice Disk\",\"mountpoint\":null,\"children\":[{\"name\":\"/dev/okdisk1\",\"size\":\"100G\",\"type\":\"part\",\"mountpoint\":null}]},{\"name\":\"/dev/isodisk\",\"size\":\"15G\",\"type\":\"disk\",\"model\":\"ISO Stick\",\"mountpoint\":null,\"children\":[{\"name\":\"/dev/isodisk1\",\"size\":\"15G\",\"type\":\"part\",\"mountpoint\":\"/run/archiso/bootmnt\"}]},{\"name\":\"/dev/mntdisk\",\"size\":\"100G\",\"type\":\"disk\",\"model\":\"Busy Disk\",\"mountpoint\":null,\"children\":[{\"name\":\"/dev/mntdisk1\",\"size\":\"100G\",\"type\":\"part\",\"mountpoint\":\"/mnt\"}]},{\"name\":\"/dev/tinydisk\",\"size\":\"1G\",\"type\":\"disk\",\"model\":\"Tiny\",\"mountpoint\":null},{\"name\":\"/dev/loop0\",\"size\":\"1.5G\",\"type\":\"loop\",\"model\":null,\"mountpoint\":null},{\"name\":\"/dev/sr0\",\"size\":\"1.3G\",\"type\":\"rom\",\"model\":null,\"mountpoint\":null}]}'
  exit 0
fi
dev=$(basename -- \"$4\")
case \"$dev\" in
  okdisk|isodisk) echo 'okdisk 107374182400 disk';;
  mntdisk) echo 'mntdisk 107374182400 disk'; echo 'mntdisk1 107269324800 part /mnt';;
  tinydisk) echo 'tinydisk 1073741824 disk';;
  *) exit 1;;
esac
" | save -f ($bin | path join "lsblk")

# fake findmnt: the ISO medium is isodisk (matches the bootmnt and airootfs probes)
"#!/bin/sh
# canned findmnt for the alx test-suite
case \"$*\" in
  */run/archiso*) echo '/dev/isodisk1';;
  *) exit 1;;
esac
" | save -f ($bin | path join "findmnt")

chmod +x ($bin | path join "lsblk") ($bin | path join "findmnt")

source ../alx.nu

# --- pure helpers -------------------------------------------------------------

expect "part-path nvme takes pN" (part-path "nvme0n1" 2) "/dev/nvme0n1p2"
expect "part-path plain disk" (part-path "sda" 1) "/dev/sda1"
expect "part-path strips /dev/" (part-path "/dev/mmcblk0" 3) "/dev/mmcblk0p3"

(expect
    "fw-map amd+amdgpu pair"
    (fw-map ["1002:abcd"])
    [linux-firmware-amdgpu linux-firmware-amd]
)
(expect
    "fw-map mediatek realtek"
    (fw-map ["14c3:1234" "10ec:5678"])
    [linux-firmware-mediatek linux-firmware-realtek]
)
expect "fw-map unknown vendor" (fw-map ["1234:5678"]) []
(expect
    "fw-map dedups"
    (fw-map ["14c3:aaaa" "14c3:bbbb"])
    [linux-firmware-mediatek]
)

(expect
    "detect-stage cmdline marker"
    (
        detect-stage {run_archiso: false, fstype: "btrfs", cmdline: "archisolabel=ARCH"}
    )
    "iso"
)
(expect
    "detect-stage overlay"
    (detect-stage {run_archiso: false, fstype: "overlay", cmdline: ""})
    "iso"
)
(expect
    "detect-stage booted"
    (detect-stage {run_archiso: false, fstype: "btrfs", cmdline: "root=UUID=x"})
    "booted"
)

# date-skew: build the HTTP date from a fixed epoch with GNU date itself
let hdr = (^date -u -d @3600 "+%a, %d %b %Y %H:%M:%S GMT")
expect "date-skew zero" (date-skew 3600 $hdr) 0
expect "date-skew one second behind" (date-skew 3601 $hdr) 1

# --- pw-set / user-groups against fixture files ---------------------------------

mkdir ($fx | path join "etc")
let shadow = $fx | path join "etc" | path join "shadow"
"root:$6$rounds=100000$abc$hashvaluehere:19000:0:99999:7:::
daemon:!:19000:0:99999:7:::
lp:*:19000:0:99999:7:::
" | save -f $shadow
expect "pw-set root" (pw-set $shadow "root") true
expect "pw-set locked !" (pw-set $shadow "daemon") false
expect "pw-set locked *" (pw-set $shadow "lp") false
expect "pw-set missing user" (pw-set $shadow "ghost") false

let passwd = $fx | path join "etc" | path join "passwd"
let group = $fx | path join "etc" | path join "group"
"ua:x:1000:1000::/home/ua:/usr/bin/nu
" | save -f $passwd
"root:x:0:
wheel:x:985:ua,root
ua:x:1000:
realtime:x:984:ua
" | save -f $group
(expect
    "user-groups primary+secondary"
    (user-groups $passwd $group "ua" | sort)
    [realtime, ua, wheel]
)
expect "user-groups missing user" (user-groups $passwd $group "ghost") []

expect "needs-passwd yes" (needs-passwd ["iso.fs" "iso.passwd"]) true
expect "needs-passwd sshd-only" (needs-passwd ["iso.sshd"]) true
expect "needs-passwd no" (needs-passwd ["iso.fs" "iso.mount"]) false

# --- settings validation ---------------------------------------------------------

let base = {
    hostname: "fallback-host"
    swap: 8
    user: "ua"
    disk: ""
}

let v = (settings-from "my-new-host" "16" "ua2" "/dev/nvme0n1" $base)
expect "settings valid host" $v.hostname "my-new-host"
expect "settings swap int" $v.swap 16
expect "settings user" $v.user "ua2"
expect "settings disk strips /dev/" $v.disk "nvme0n1"
let bad = (settings-from "not valid!" "9999" "1bad" "" $base)
expect "settings bad host falls back" $bad.hostname "fallback-host"
expect "settings huge swap falls back" $bad.swap 8
expect "settings bad user falls back" $bad.user "ua"
expect "settings empty disk falls back" $bad.disk ""

# --- fstab-gaps (shared by storage.fstab + iso.fstab) -----------------------------

with-env {ALX_ROOT: $fx, ALX_STAGE: "booted"} {
    let fstab = (sp etc fstab)
    let subvol_lines = ($SUBVOLS | each {|s|
        $"UUID=x /mnt btrfs noatime,compress=zstd:1,subvol=/($s) 0 0"
    })
    ($subvol_lines | str join "\n") + "\nUUID=esp /boot vfat rw,relatime 0 2\n/swap/swapfile none swap defaults 0 0\n"
        | save -f $fstab
    expect "fstab complete -> no gaps" (fstab-gaps) []
    open --raw $fstab
        | lines
        | where {|l| not ($l =~ "subvol=/@db") }
        | str join "\n"
        | $"($in)\n"
        | save -f $fstab
    expect "fstab missing @db" (fstab-gaps) [@db]
    "" | save -f $fstab
    expect "fstab empty" (fstab-gaps) ["fstab empty"]
}

# --- plan bodies (pure: build the steps, assert their text) ------------------------

let ctx = {
    s: $base
    arch: "x86_64"
    pkgs: []
}

let ctx_disk = {
    s: {
        hostname: "h"
        swap: 8
        user: "ua"
        disk: "sda"
    }
    arch: "x86_64"
    pkgs: []
}

let disk_plan = do (tasks-iso | where id == "iso.disk" | get 0.plan) $ctx_disk
expect "iso.disk plan 3 steps" ($disk_plan | length) 3
expect "iso.disk zap" ($disk_plan | get 0.sh) "sgdisk --zap-all /dev/sda"
let zap = $disk_plan | get 1.sh
expect "iso.disk ef00 + rest" (
    ($zap =~ "sgdisk -n 1:0:") and ($zap =~ "1G") and ($zap =~ "ef00") and ($zap =~ "-n 2:0:0 /dev/sda")
) true
(expect
    "iso.disk partprobe"
    (($disk_plan | get 2.sh) =~ "partprobe /dev/sda")
    true
)

let mount_cmds = do (tasks-iso | where id == "iso.mount" | get 0.plan) $ctx_disk | get sh
expect "iso.mount 17 steps" ($mount_cmds | length) 17
(expect
    "iso.mount root @"
    ("mount -o noatime,compress=zstd:1,subvol=/@ /dev/sda2 /mnt" in $mount_cmds)
    true
)
expect "iso.mount home compress" (
    "mount -o noatime,compress=zstd:1,subvol=/@home /dev/sda2 /mnt/home" in $mount_cmds
) true
(expect
    "iso.mount db without compress"
    ("mount -o subvol=/@db /dev/sda2 /mnt/db" in $mount_cmds)
    true
)
(expect
    "iso.mount snapshots without compress"
    ("mount -o subvol=/@snapshots /dev/sda2 /mnt/.snapshots" in $mount_cmds)
    true
)
(expect
    "iso.mount swap without compress"
    ("mount -o subvol=/@swap /dev/sda2 /mnt/swap" in $mount_cmds)
    true
)
(expect
    "iso.mount z compress"
    (
        "mount -o noatime,compress=zstd:1,subvol=/@z /dev/sda2 /mnt/z" in $mount_cmds
    )
    true
)
expect "iso.mount ESP" ("mount /dev/sda1 /mnt/boot" in $mount_cmds) true
expect "iso.mount nocow db" ("chattr +C /mnt/db" in $mount_cmds) true
expect "iso.mount mkdir includes n" (
    $mount_cmds | any {|c| $c == "mkdir -p /mnt/{boot,g,m,o,c,x,z,db,home,var/log,.snapshots,swap,n}" }
) true

# --- iso.cache + ordering ---------------------------------------------------
# genfstab (iso.fstab) runs AFTER the SSD binds (iso.cache) so the binds are
# visible to it; the keep filter is what keeps them out of the target fstab.
let iso_ids = tasks-iso | get id

let fstab_i = (
    $iso_ids
    | enumerate
    | where {|r| $r.item == "iso.fstab" }
    | get 0.index
)

let cache_i = (
    $iso_ids
    | enumerate
    | where {|r| $r.item == "iso.cache" }
    | get 0.index
)

let fw_i = (
    $iso_ids
    | enumerate
    | where {|r| $r.item == "iso.firmware" }
    | get 0.index
)

let strap_i = (
    $iso_ids
    | enumerate
    | where {|r| $r.item == "iso.pacstrap" }
    | get 0.index
)
(expect
    "iso order fstab last before pacstrap"
    (($cache_i < $fstab_i) and ($fstab_i < $strap_i))
    true
)
let cache_sh = do (tasks-iso | where id == "iso.cache" | get 0.plan) null | get 0.sh
expect "iso.cache idempotent skip" ($cache_sh =~ "^if src=") true
(expect
    "iso.cache binds /n"
    ("mount --bind /run/alx-ssd/n /mnt/n" in $cache_sh)
    true
)
(expect
    "iso.cache binds pkg"
    (
        "mount --bind /mnt/n/pacman/x86_64/pkg /mnt/var/cache/pacman/pkg" in $cache_sh
    )
    true
)
(expect
    "iso.cache binds sync"
    (
        "mount --bind /mnt/n/pacman/x86_64/sync /mnt/var/lib/pacman/sync" in $cache_sh
    )
    true
)
expect "iso.cache skips mounted parts" ($cache_sh =~ "MOUNTPOINT") true

let fstab_plan = do (tasks-iso | where id == "iso.fstab" | get 0.plan) null
expect "iso.fstab 3 steps" ($fstab_plan | length) 3
(expect
    "iso.fstab candidate file"
    (($fstab_plan | get 0.sh) =~ "genfstab -U /mnt > /run/alx/fstab.all")
    true
)
expect "iso.fstab keep filter" (
    (($fstab_plan | get 1.sh) =~ "fstab-keep.nuon") and (($fstab_plan | get 1.sh) =~ "awk -v keep")
) true
expect "iso.fstab default keep" (
    ($fstab_plan | get 1.sh) =~ "keep='/\\|/home\\|/db[^']*'"
) true

# behavioral: the real filter step must keep the core lines and drop binds
let ffx = $nu.temp-dir | path join $"alx-fstab-fx-(random uuid)"
mkdir $ffx $"($ffx)/alx" $"($ffx)/etc"
let kfx = $ffx | path join "keep.nuon"
let afx = $ffx | path join "fstab.all"
let ofx = $ffx | path join "fstab"
# same writer format as tui-main's keep file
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
| each {|t| $'"($t)"' }
| str join "\n"
| save -f $kfx
"# Generated by genfstab -U /mnt
UUID=R  /  btrfs  rw,subvol=/@ 0 0
UUID=R  /home  btrfs  rw,subvol=/@home 0 0
UUID=R  /z  btrfs  rw,subvol=/@z 0 0
UUID=E  /boot  vfat  rw 0 2
/swap/swapfile  none  swap  defaults 0 0
UUID=S  /n  ext4  rw 0 0
UUID=S  /var/cache/pacman/pkg  ext4  rw 0 0
tmpfs  /mnt/var/lib/weird  tmpfs  rw 0 0
# /dev/disk/by-uuid/S  comment above a dropped bind
" | save -f $afx
let filter_sh = (
    (do (tasks-iso | where id == "iso.fstab" | get 0.plan) null | get 1.sh)
    | str replace --all "/run/alx/fstab-keep.nuon" $kfx
    | str replace --all "/run/alx/fstab.all" $afx
    | str replace --all "/mnt/etc/fstab" $ofx
)
^bash -c $filter_sh
let out = (open $ofx | str join "
")
expect "filter keeps /" ($out =~ "subvol=/@ ") true
expect "filter keeps /z" ($out =~ "subvol=/@z") true
(expect
    "filter keeps swap"
    (($out | lines | any {|l| $l =~ "^/swap/swapfile"}))
    true
)
expect "filter drops SSD bind" ($out =~ "/var/cache/pacman/pkg") false
expect "filter drops tmpfs cruft" ($out =~ "weird") false
expect "filter drops stale comment" ($out =~ "comment above") false
let keep_n = (
    do { ^grep -o '\"[^\"]*\"' $kfx }
    | complete
    | get stdout
    | lines
    | length
)
expect "keep file parses to 13" $keep_n 13

let strap = do (tasks-iso | where id == "iso.pacstrap" | get 0.plan) $ctx | get 0.sh
expect "iso.pacstrap single step" ($strap =~ "^pacstrap -K /mnt ") true
(expect
    "iso.pacstrap bootloader"
    (($strap =~ " limine ") and ($strap =~ " efibootmgr"))
    true
)

# --- iso-queue ordering + prio ---------------------------------------------
# reflector must sit between iso.cache and iso.pacstrap: it refreshes the
# LIVE mirrorlist, and pacstrap (which uses the host config) downloads
# ~300 MB of kernel+firmware with it; the passwd/sshd/finish trio stays last
let qfx = (
    ["preflight.net" "iso.disk" "iso.cache" "iso.pacstrap" "iso.fstab" "iso.finish"]
    | each {|i| {id: $i} }
)

let rfx = [
    {id: "mirrors.reflector"}
    {id: "base.user"}
    {id: "mdrv.u27"}
]

let qids = (iso-queue $qfx $rfx)
expect "iso queue order" ($qids | get id) [
    "preflight.net"
    "iso.disk"
    "iso.cache"
    "mirrors.reflector"
    "iso.pacstrap"
    "iso.fstab"
    "base.user"
    "mdrv.u27"
    "iso.finish"
]
expect "prio gate" (prio-of "preflight.net" true) "1"
expect "prio wifi gate" (prio-of "base.wifi" false) "1"
expect "prio passwd last" (prio-of "base.passwd" false) "5"
expect "prio sshd last" (prio-of "iso.sshd" true) "5"
expect "prio boot" (prio-of "boot.limine" false) "3"
expect "prio reflector iso" (prio-of "mirrors.reflector" true) "2"
expect "prio reflector booted" (prio-of "mirrors.reflector" false) "4"
expect "prio core storage" (prio-of "storage.swapfile" false) "2"
expect "prio snapshots extra" (prio-of "snapshot.cron" false) "4"
expect "prio mdrv extra" (prio-of "mdrv.u27" false) "4"
let strap_pkgs = $strap | split row " "
expect "iso.pacstrap wireless-regdb" ("wireless-regdb" in $strap_pkgs) true
expect "iso.pacstrap ucode" ((ucode) in $strap_pkgs) true
expect "iso.pacstrap extras" (
    ["nushell" "git" "fzf" "unison" "realtime-privileges"]
    | all {|p| $p in $strap_pkgs }
) true

let swap_plan = do (tasks-iso | where id == "iso.swap" | get 0.plan) $ctx
(expect
    "iso.swap rm first"
    (($swap_plan | get 0.sh) == "rm -f /mnt/swap/swapfile")
    true
)
(expect
    "iso.swap mkswapfile 8G"
    ($swap_plan | get 1.sh)
    "btrfs filesystem mkswapfile --size 8G /mnt/swap/swapfile"
)
(expect
    "iso.swap chmod 600"
    ($swap_plan | get 2.sh)
    "chmod 600 /mnt/swap/swapfile"
)

let fstab_plan = do (tasks-iso | where id == "iso.fstab" | get 0.plan) $ctx
(expect
    "iso.fstab overwrites"
    ($fstab_plan | get 0.sh)
    "mkdir -p /run/alx; genfstab -U /mnt > /run/alx/fstab.all"
)
(expect
    "iso.fstab append has unless"
    ($fstab_plan | get 2.unless)
    "^/swap/swapfile\\s"
)

let passwd_plan = do (tasks-iso | where id == "iso.passwd" | get 0.plan) $ctx
(expect
    "iso.passwd chroot chpasswd"
    ($passwd_plan | get 0.ch)
    "chpasswd < /run/alx/passwd.txt"
)
(expect
    "iso.passwd removes the secret file"
    ($passwd_plan | get 1.ch)
    "rm -f /run/alx/passwd.txt"
)

# --- registry invariants ----------------------------------------------------------

let ids = tasks | get id
expect "registry ids unique" (($ids | length) == ($ids | uniq | length)) true
expect "registry every task has check+plan" (
    tasks | all {|t| (($t.check | describe) =~ "^closure") and (($t.plan | describe) =~ "^closure") }
) true
expect "iso tasks registered" (tasks-iso | length) 16
expect "iso group uniform" (tasks-iso | all {|t| $t.group == "iso" }) true
expect "booted count" (
    with-env {ALX_STAGE: "booted"} { tasks | length }
) 27

# --- disk-problems against the fake binaries ---------------------------------------

# PATH can be a colon-joined string or a list depending on the environment
let newpath = (if ($env.PATH | describe | str starts-with "list") {
    [$bin] ++ $env.PATH
} else {
    [$bin, $env.PATH]
})
with-env {PATH: $newpath} {
    expect "disk-problems none chosen" (disk-problems "") ["no disk chosen (fill the DISK field)"]
    expect "disk-problems missing device" (disk-problems "nodisk") ["/dev/nodisk does not exist"]
    expect "disk-problems ok" (disk-problems "okdisk") []
    expect "disk-problems iso medium" ("that is the ISO medium itself" in (disk-problems "isodisk")) true
    expect "disk-problems mounted" (disk-problems "mntdisk" | any {|w| $w =~ "mounted partitions" }) true
    expect "disk-problems too small" ("smaller than 20 GiB" in (disk-problems "tinydisk")) true
}

(expect
    "pick-dev from record"
    (pick-dev {action: "submit", selected: {dev: "/dev/vda"}})
    "/dev/vda"
)
expect "fstab-default-keep 13" (fstab-default-keep | length) 13

# --- preferences: scaffold file + pref-driven plans -------------------------
with-env {ALX_ROOT: $fx, ALX_STAGE: "booted"} {
    # no prefs file yet -> defaults
    expect "pref default keymap" (pref (prefs-load) "keymap" "us") "us"
    expect "pref default keep empty" (pref (prefs-load) "keep-mounts" []) []

    # write a prefs file by hand (what the scaffold / TUI would produce)
    mkdir ($fx | path join "etc" "alx")
    {
        hostname: "pc-baru"
        swap: 16
        keymap: "de"
        extra-locales: ["id_ID.UTF-8 UTF-8"]
        keep-mounts: ["/" "/home"]
    }
    | to nuon
    | save -f ($fx | path join "etc" "alx" "prefs.nuon")

    expect "pref reads keymap" (pref (prefs-load) "keymap" "us") "de"
    expect "prefs-load merges fields" (prefs-load | get hostname) "pc-baru"

    # vconsole plan writes the pref keymap
    let vc = (find-task "base.vconsole")
    expect "vconsole plan uses prefs" (
        (do $vc.plan null | get 0.content) == "KEYMAP=de\n"
    ) true

    # locale plan gains one append step per extra locale
    let loc = (find-task "base.locale")
    let loc_steps = (do $loc.plan null)
    expect "locale plan 5 steps" ($loc_steps | length) 5
    expect "locale extra step" (
        ($loc_steps | get 2.append) =~ "locale.gen"
    ) true
    expect "locale extra content" (($loc_steps | get 2.content) =~ "id_ID") true

    # mount picker prefills: keep-mounts marks only the listed targets
    let rows = (
        fstab-rows
        | each {|r| $r | update keep ($r.target in (pref (prefs-load) "keep-mounts" [])) }
    )
    expect "picker prefill root" (($rows | where {|r| $r.target == "/" } | get 0.keep)) true
    expect "picker prefill db off" (($rows | where {|r| $r.target == "/db" } | get 0.keep)) false
    expect "picker prefill z off" (($rows | where {|r| $r.target == "/z" } | get 0.keep)) false
}

# boot.limine-conf: resolvable root -> the write step; unresolvable (fresh
# ISO before iso.mount) -> the guard step explaining what to do
let lc = (find-task "boot.limine-conf")
let lc_plan = (do $lc.plan null)
if ($lc_plan | get 0.sh? | default "") =~ "iso.mount has not run" {
    expect "limine guard explains" true true
} else {
    expect "limine writes rootflags" (
        (($lc_plan | get 0.content) =~ "rootflags=subvol=@")
    ) true
}
(expect
    "pick-dev from list"
    (pick-dev {action: "submit", selected: [{dev: "/dev/sda"}]})
    "/dev/sda"
)
expect "pick-dev skipped" (pick-dev {action: "quit"}) ""

with-env {PATH: $newpath} {
    let ch = (disk-choices)
    expect "disk-choices hides iso medium" ("/dev/isodisk" in ($ch | get dev)) false
    expect "disk-choices disks only" (($ch | get dev | any {|d| $d =~ "loop|sr0" })) false
    expect "disk-choices lists okdisk" ("/dev/okdisk" in ($ch | get dev)) true
    expect "disk-choices model kept" (($ch | where {|r| $r.dev == "/dev/okdisk" } | get 0.model) == "Nice Disk") true
    expect "disk-choices flags mounted" (($ch | where {|r| $r.dev == "/dev/mntdisk" } | get 0.note) =~ "mounted") true
    expect "disk-choices flags small" (($ch | where {|r| $r.dev == "/dev/tinydisk" } | get 0.note) =~ "smaller than 20 GiB") true
}

# --- exec-plan dry run --------------------------------------------------------------

# ALX_ROOT routes write/append into the fixture; ALX_DRY records commands
with-env {
    ALX_ROOT: $fx
    ALX_STAGE: "booted"
    ALX_DRY: "1"
    ALX_DRY_LOG: ($work | path join "dry.log")
} {
    let drylog = $work | path join "dry.log"
    rm --force $drylog
    let dummy = {
        id: "unit.dummy"
        group: "unit"
        task: "dummy"
        kind: "apply"
        arch: "any"
        does: ""
        hint: ""
        check: {|_| st "todo" "x" }
        plan: {|_|
            [
                {sh: "echo one"}
                {write: (sp etc dummy.conf), content: "hello\n"}
                {append: (sp etc dummy.conf), content: "more\n", unless: "^hello"}
                {ch: "pacman -S x"}
                {as: "ua", sh: "whoami"}
                {as: "ua", ch: "useradd x"}
                {sh: "false"}
                {sh: "echo after-fail"}
            ]
        }
    }
    let code = (exec-plan $dummy {s: $base, arch: "x86_64", pkgs: []})
    expect "exec dry never fails" $code 0
    let cmds = open --raw $drylog | lines
    expect "exec dry records sh" ($cmds | get 0) "sh -c echo one"
    expect "exec dry records write" ($cmds | any {|c| $c =~ "^write " }) true
    expect "exec dry skips append via unless" (
        ($cmds | any {|c| $c =~ "^append " }) and ((open --raw (sp etc dummy.conf)) == "hello\n")
    ) true
    expect "exec dry records ch (booted: plain sh)" ("sh -c pacman -S x" in $cmds) true
    expect "exec dry records as" ("as ua sh -c whoami" in $cmds) true
    expect "exec dry records as+ch" ("sudo -H -u ua sh -c useradd x" in $cmds) true

    # real run: a failing step stops the plan with its exit code
    let faildummy = {
        id: "unit.fail"
        group: "unit"
        task: "fail"
        kind: "apply"
        arch: "any"
        does: ""
        hint: ""
        check: {|_| st "todo" "x" }
        plan: {|_|
            [
                {sh: "false"}
                {write: (sp etc never.conf), content: "nope\n"}
            ]
        }
    }
    let fcode = (with-env {ALX_DRY: "0"} { exec-plan $faildummy {s: $base, arch: "x86_64", pkgs: []} })
    expect "exec stops on failure with its code" $fcode 1
    expect "exec stops before later steps" ((sp etc never.conf) | path exists) false

    # unless ABSENT -> the append lands
    let dummy2 = {
        id: "unit.dummy2"
        group: "unit"
        task: "dummy2"
        kind: "apply"
        arch: "any"
        does: ""
        hint: ""
        check: {|_| st "todo" "x" }
        plan: {|_|
            [
                {write: (sp etc other.conf), content: "one\n"}
                {append: (sp etc other.conf), content: "two\n", unless: "^two$"}
            ]
        }
    }
    let code2 = (exec-plan $dummy2 {s: $base, arch: "x86_64", pkgs: []})
    expect "exec append exits 0" $code2 0
    expect "exec append lands when unless misses" (open --raw (sp etc other.conf)) "one\ntwo\n"
}

# --- dep-aware topo + skip set -------------------------------------------------
# topo covers the registry exactly once, deps ordered before dependents
let tids = (topo-ids)
expect "topo covers the registry once" ($tids | length) (tasks | length)
expect "topo has no dupes" ($tids | uniq -d | length) 0
let im = (
    $tids
    | enumerate
    | where item == iso.mount
    | get 0.index
)

let is = (
    $tids
    | enumerate
    | where item == iso.subvol
    | get 0.index
)
expect "topo orders iso.subvol before iso.mount" ($im > $is) true

# classify: skipped state survives, done beats it
expect "classify: skipped state survives" (
    classify-rows [{id: "t", state: "skipped", running: false}] false | get 0 | get state
) "skipped"
expect "classify: done beats skipped" (
    classify-rows [{id: "t", state: "done", running: false}] false | get 0 | get state
) "done"

# --- plan text: render + parse round-trip (the edit engine) --------------------
let rt_s = {
    hostname: "alxbox"
    swap: 16
    user: "ua"
    timezone: "Asia/Jakarta"
    locales: ["en_US.UTF-8 UTF-8"]
    keymap: "us"
    disk: "nvme0n1"
    "sudoers-mode": "nopasswd"
    "firmware-pkgs": []
    pkgs: []
    "reflector-args": ""
    skip: []
}

let rt_task = {
    id: "rt"
    group: "rt"
    task: "rt"
    kind: "apply"
    prio: 1
    arch: "any"
    does: ""
    hint: ""
    check: {|_| st "todo" "" }
    plan: {|_|
        [
            {sh: "echo plain"}
            {ch: "locale-gen"}
            {as: "ua", sh: "systemctl --user status"}
            {as: "ua", ch: "whoami"}
            {
                write: "/tmp/rt-file"
                content: ["one" "two"]
            }
            {
                append: "/tmp/rt-app"
                content: ["app"]
                unless: "^app"
            }
        ]
    }
}

let rt_text = (render-plan $rt_task $rt_s)
let rt_p = (parse-plan $rt_text)
expect "round-trip parses" $rt_p.ok true
expect "round-trip keeps 6 steps" ($rt_p.steps | length) 6
expect "step0 stays sh" ($rt_p.steps | get 0 | get sh?) "echo plain"
expect "step1 stays ch" ($rt_p.steps | get 1 | get ch?) "locale-gen"
expect "step2 carries as" ($rt_p.steps | get 2 | get as?) "ua"
expect "step3 carries as+ch" ($rt_p.steps | get 3 | get ch?) "whoami"
expect "write keeps content" ($rt_p.steps | get 4 | get content) ["one" "two"]
expect "append keeps unless" ($rt_p.steps | get 5 | get unless?) "^app"

# re-rendering parsed steps must be a fixed point (stable across edits)
let rt_task2 = $rt_task | merge {plan: {|| $rt_p.steps }}
let rt_text2 = (render-plan $rt_task2 $rt_s)
expect "re-render is a fixed point" $rt_text2 $rt_text

# parse refuses garbage instead of guessing
(expect
    "unknown directive is an error"
    (parse-plan "## bogus x\necho hi").ok
    false
)
expect "content line outside write is an error" (parse-plan "| stray").ok false
expect "empty text parses to zero steps" (parse-plan "   ").steps []

# skip set lives in prefs — scaffold it by hand under the fixture root
# (the tests never touch the real /run/alx prefs path)
with-env {ALX_ROOT: $fx, ALX_STAGE: "booted"} {
    mkdir ($fx | path join "etc" "alx")
    let pf = $fx | path join "etc" "alx" "prefs.nuon"
    {hostname: "pc", swap: 16, user: "ua", disk: "nvme0n1", skip: ["iso.disk" "iso.swap"]}
    | to nuon | save -f $pf
    expect "skip-set reads prefs" (skip-set) ["iso.disk" "iso.swap"]
    {hostname: "pc", swap: 16, user: "ua", disk: "nvme0n1", skip: ["iso.swap"]}
    | to nuon | save -f $pf
    expect "skip-set drops reset ids" (skip-set) ["iso.swap"]
    "" | save -f $pf
}

# --- summary -------------------------------------------------------------------------

let fails = (fail-count)
rm -f (fail-path)
if $fails == 0 {
    print "ALL PASS"
    exit 0
} else {
    print $"FAILURES: ($fails)"
    exit 1
}

# --- per-task tool guard -------------------------------------------------
# every task id is covered by the map (uncovered = unguarded)
expect "tool map covers all tasks" (
    (tasks | get id | where {|i| not ($i in (task-tools | columns)) } | is-empty)
) true
# this dev box has every live-host tool the registry needs
(expect
    "tools-missing empty on a full system"
    (tools-missing "base.pacman-key")
    []
)
# a stripped PATH hides curl — the guard must name it
expect "tools-missing names curl without PATH" (
    with-env {PATH: []} { tools-missing "preflight.net" }
) [curl]

# --- CLI surface: kv args, classify, clean-label, completions --------------

# kv-parse: value keeps "=" and spaces (split once on the first "=")
expect "kv-parse keeps = and spaces in values" (
    kv-parse ["reflector_args=--latest 20 --sort=rate"]
) [
    {key: "reflector_args", val: "--latest 20 --sort=rate"}
]

# kv-apply through the same set-pref as the TUI forms: hyphen aliases
# normalize, locales split on spaces, swap lands as an int — in prefs AND
# in the returned settings
with-env {ALX_ROOT: $fx, ALX_STAGE: "booted"} {
    let s2 = (kv-apply [
        "sudoers-mode=password"
        "extra-locales=fr_FR.UTF-8 de_DE.UTF-8"
        "swap=16"
    ] (default-settings))
    let p = open ($fx | path join "etc" "alx" "prefs.nuon")
    let ok1 = $p.sudoers-mode == "password"
    let ok2 = $p.extra-locales == ["fr_FR.UTF-8" "de_DE.UTF-8"]
    let ok3 = $p.swap == 16
    let ok4 = $s2.swap == 16
    expect "kv-apply writes TUI-identical prefs (alias + split + int)" [$ok1 $ok2 $ok3 $ok4] [true true true true]
    # a non-numeric swap falls back to the current setting, no raise
    expect "kv-apply swap=abc falls back to current" (
        kv-apply ["swap=abc"] (default-settings) | get swap
    ) (default-settings | get swap)
    # unknown keys refuse loudly (catchable by the caller)
    expect "kv-apply unknown key raises" (
        try {
            kv-apply ["bogus=1"] (default-settings)
            "no-raise"
        } catch {|e|
            "raised"
        }
    ) "raised"
}

# classify-rows: blocked names ONLY the not-done deps of the real registry
let cls_in = [
    {id: "base.user", state: "done", running: false}
    {id: "mdrv.repo", state: "todo", running: false}
    {id: "mdrv.paru", state: "todo", running: false}
]

let cls_out = (classify-rows $cls_in true)
expect "classify: blocked names only live deps" (
    $cls_out | where id == "mdrv.paru" | get 0 | select state blocked
) {
    state: "blocked"
    blocked: ["mdrv.repo"]
}
expect "classify: done wins over everything" (
    $cls_out | where id == "base.user" | get 0 | get state
) "done"
expect "classify: dep-free todo stays todo" (
    $cls_out | where id == "mdrv.repo" | get 0 | get state
) "todo"
# running beats todo while the queue lives; a dead queue sweeps the flag
expect "classify: live queue keeps running" (
    classify-rows [{id: "t", state: "todo", running: true}] true | get 0 | get state
) "running"
expect "classify: dead queue sweeps the running flag" (
    classify-rows [{id: "t", state: "todo", running: true}] false | get 0 | select state running
) {state: "todo", running: false}

# clean-label strips every status glyph + prio prefix
expect "clean-label strips every status glyph" [
    (clean-label "✓2 pacman-key init")
    (clean-label "◐1 running now")
    (clean-label "✗3 failed once")
    (clean-label "»4 queued up")
] ["pacman-key init" "running now" "failed once" "queued up"]

# completions mirror the registry: same ids, same order, real descriptions
expect "completions cover the registry in order" (
    task-id-comp "" | get value
) (tasks | get id)
expect "completions carry non-empty descriptions" (
    task-id-comp "" | any {|c| $c.description | is-empty }
) false
