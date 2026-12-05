#!/usr/bin/env nu
# publish.nu — push main and wait until GitHub Pages serves the new alx.nu.
# Pages + its CDN can take minutes to catch up; the ?v=<sha> query busts the CDN cache
# so the check sees the origin's answer as soon as the build is done.

const BASE = 'https://mdrv.github.io/alx'
const FILE = 'alx.nu'

def q [cmd: list<string>] {
    try {
        run-external ...$cmd | complete
    } catch {|_|
        {exit_code: 127, stdout: "", stderr: "command not found"}
    }
}

def main [--remote: string = "gh"] {
    let dirty = (q [git status --porcelain]).stdout
    if not ($dirty | str trim | is-empty) {
        error make {msg: "working tree is dirty — commit first"}
    }
    let sha = (q [git rev-parse --short HEAD]).stdout | str trim
    print $"pushing ($sha) to ($remote)/main…"
    let push = (q [git push $remote main])
    if $push.exit_code != 0 {
        error make {msg: $"git push failed: ($push.stderr | str trim)"}
    }

    let want = open --raw $FILE | hash sha256
    mut ok = false
    mut waited = 0
    for _ in 1..60 {
        let got = try {
            http get --max-time 20sec $"($BASE)/($FILE)?v=($sha)" | hash sha256
        } catch {|_|
            ""
        }
        if $got == $want {
            $ok = true
            break
        }
        sleep 10sec
        $waited = ($waited + 10)
        print $"  still waiting… ($waited)s"
    }
    if not $ok {
        error make {
            msg: $"Pages did not serve ($FILE) from ($sha) within 10 min — check https://github.com/mdrv/alx/actions"
        }
    }
    print $"live: ($BASE)/($FILE)  (hash sha256 ($want | str substring 0..11))"
    print $"one-liner: curl -fsSL ($BASE)/alx.sh | sh"
}
