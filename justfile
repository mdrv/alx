set shell := ["bash", "-cu"]

default:
	@just --list

# parse-check every nushell script (what pre-commit runs)
check:
	@nu -c 'for f in ["{{justfile_directory()}}/alx.nu", "{{justfile_directory()}}/scripts/publish.nu"] { if (nu-check $f) == false { print $"✗ ($f)"; nu-check --debug $f; exit 1 }; print $"✓ ($f)" }'

# format everything in place (alias: fix)
dprint-fmt:
	@dprint fmt

# fail if something is unformatted
dprint-check:
	@dprint check

alias fix := dprint-fmt

# scan the tree for leaked secrets (skipped with a notice when gitleaks is missing)
secrets:
	@if command -v gitleaks >/dev/null 2>&1; then gitleaks git; else echo "gitleaks missing — skipped"; fi

# engine tests against fixtures (ALX_DRY + fake binaries; needs nu >= 0.117)
test:
	@nu scripts/test.nu

# push main and wait until GitHub Pages serves the new alx.nu
publish remote="gh":
	@nu scripts/publish.nu --remote {{remote}}
