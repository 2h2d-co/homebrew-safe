# homebrew-safe

Supply-chain safety commands for Homebrew. Prevents upgrading to versions released too recently — giving the community time to discover compromised or broken releases.

## Install

Recommended Homebrew formula install:

```sh
brew install 2h2d-co/tap/brew-safe
brew safe-outdated --help
brew safe-upgrade --help
brew safe-install --help
```

If you previously installed the legacy tap command, untap it so Homebrew uses the formula-provided wrappers:

```sh
brew untap 2h2d-co/safe
```

Legacy tap install:

```sh
brew tap 2h2d-co/safe
brew trust 2h2d-co/safe
```

Homebrew requires non-official tap commands to be trusted before loading them from the legacy tap.

## Commands

### `brew safe-install`

Install uninstalled Homebrew/core formulae and casks at the newest versions that
pass the release date safety gate. If the current formula or cask is too new,
`safe-install` selects a historical formula and bottle or a historical cask file.

```sh
# Preview the selected safe versions
brew safe-install --dry-run --before=2026-08-01 mise usage

# Install the selected versions
brew safe-install --before=2026-08-01 mise usage

# Install a cask; --cask is needed only when a formula has the same name
brew safe-install --cask font-jetbrains-mono
```

All named formulae and casks must be uninstalled. Before installing anything,
`safe-install` checks each selected bottle's runtime dependencies and each cask's
`depends_on formula:` and `depends_on cask:` dependencies, and adds the missing or
outdated ones to the plan, as [`safe-upgrade`](#brew-safe-upgrade) describes.
Homebrew never resolves a dependency to an ungated version. Formulae are installed
before casks.

### `brew safe-outdated`

List outdated formulae and casks that are safe to upgrade based on release date.
Like `brew outdated`, this auto-updates Homebrew first unless `HOMEBREW_NO_AUTO_UPDATE=1` is set.

```sh
# List safe-to-upgrade packages using the configured cutoff, e.g. before: "30d".
# There is no hardcoded default cutoff.
# For Homebrew/core formulae, this can surface the latest safe intermediate version
# if the newest available version is still too new.
brew safe-outdated

# Override cutoff
brew safe-outdated --before=7d

# Verbose: shows safe, blocked-by-dependencies, too-new, date-unknown, and pinned sections.
# Safe entries also show both the chosen safe target and the latest available version
# when they differ.
brew safe-outdated --verbose

# JSON output
brew safe-outdated --json

# Only formulae or casks
brew safe-outdated --formula
brew safe-outdated --cask

# Include auto-updating casks and casks with version :latest
brew safe-outdated --cask --greedy

# More selective cask inclusion
brew safe-outdated --cask --greedy-latest
brew safe-outdated --cask --greedy-auto-updates

# Check specific packages
brew safe-outdated node jq curl firefox
```

### `brew safe-upgrade`

Upgrade only the packages that pass the release date safety gate.
Like `brew upgrade`, this auto-updates Homebrew first unless `HOMEBREW_NO_AUTO_UPDATE=1` is set.
For the internal Homebrew upgrade/install calls, `safe-upgrade` disables Homebrew's
ask mode and installed-dependents check so outdated reverse dependencies are not
upgraded unless they also pass the safety gate.
For Homebrew/core formulae, this can upgrade to the latest safe intermediate version
when the newest version is still too new.

Both `safe-outdated` and `safe-upgrade` check each formula target bottle's exact
runtime dependency requirements before listing it as safe. Each required dependency
must be installed at a version that satisfies the requirement, or have a safe target
that does. A missing dependency with such a target is added to the plan as an install,
and an outdated one as an upgrade, even when it is not named. These entries show which
formulae require them, and `--json` lists them under `required_by`. When a dependency
has no such target, the formula falls back to an older safe Homebrew/core version
whose requirements are met. If no such version exists, it is listed as blocked by
dependencies with the unmet requirements, and `safe-upgrade` skips it.

During an upgrade, safe dependency targets are installed first. New dependencies are
installed with `brew install --as-dependency`, so `brew autoremove` can remove them
once nothing needs them. `safe-upgrade` checks the requirements again before each
install, so Homebrew cannot resolve a dependency to an unsafe newer version.

A cask's `depends_on formula:` and `depends_on cask:` dependencies get the same
treatment. Homebrew accepts any installed version of them, so any passing version
satisfies the cask. Without one, the cask is blocked by dependencies. The cask file is
parsed, not evaluated, to read them. Homebrew still installs a missing unpacking tool
that a download needs, such as `unar` for RAR archives, at its current version,
because the download's format is known only after the download.

```sh
# Upgrade safe packages
brew safe-upgrade

# Dry run
brew safe-upgrade --dry-run

# Override cutoff
brew safe-upgrade --before=14d

# Only formulae or casks
brew safe-upgrade --formula
brew safe-upgrade --cask

# Include auto-updating casks and casks with version :latest
brew safe-upgrade --cask --greedy

# More selective cask inclusion
brew safe-upgrade --cask --greedy-latest
brew safe-upgrade --cask --greedy-auto-updates

# List planned upgrades with release dates and ages first,
# and show Homebrew's verification and post-install steps
brew safe-upgrade --verbose

# Upgrade specific packages only if they are safe
brew safe-upgrade node jq firefox
```

## Configuration

Create `~/.config/brew-safe/config.yaml`:

```yaml
# Global default — recommended (no hardcoded fallback)
before: "30d"

# Per-formula overrides (use full_name for non-core taps)
formula:
  node:
    before: "7d"
  "python@3.13":
    before: "90d"
  "user/tap/custom-formula":
    before: "60d"

# Per-cask overrides
cask:
  firefox:
    before: "14d"
```

**Resolution order:** `--before` CLI flag > per-item config > global config.

A global `before` is recommended. If omitted, only items with per-item `before`
values can be evaluated; other known-date items are skipped as `no_cutoff`.

**Supported `before` formats:**
- Relative: `7d`, `30d`, `6m`, `1y`
- Absolute: `2026-01-01`, `2026-01-01T00:00:00Z`

## How it works

### Formulae

Looks up the bottle publication date from GHCR (GitHub Container Registry) manifest annotations. This is the date the bottle was published, not when the source was tagged.

If the newest Homebrew/core formula release is too new, `safe-outdated` and `safe-upgrade`
can walk recent formula history and select the latest safe intermediate bottle instead.
This historical lookup is limited to `homebrew/core`, searches recent commit history,
depends on Homebrew's formula commit message patterns, and requires GHCR bottle metadata
for the historical target.

### Casks

Looks up verified GitHub commits for the cask's source file via the GitHub API. Set `HOMEBREW_GITHUB_API_TOKEN` or `GITHUB_TOKEN` to avoid rate limits.

For casks, the date of the oldest verified commit that carries a version is used
as a proxy for release age. It is not the upstream vendor's actual release date.
Unsigned commits are skipped. When the version bump itself is unsigned, the date
comes from a later verified commit, so the reported date is later than the bump.

If the newest cask version is too new, `safe-outdated`, `safe-upgrade`, and
`safe-install` can walk recent cask history and select the latest safe intermediate
version. The cask file installed for a version is the newest verified one whose
checksums match the file that first carried the version, so later fixes to the file
are picked up but the downloaded artifact is the one that aged. Casks are installed
and upgraded from that verified cask file through a temporary Homebrew tap, so
Homebrew still verifies the cask checksum. Homebrew accepts only package names as
arguments, so the command passes the tap-qualified name, such as
`2h2d-co/safe-temp-<id>/ngrok`. The command trusts that tap with `brew trust` for
the install or upgrade and untrusts it afterwards. If an install or upgrade is
interrupted, the next `safe-outdated`, `safe-upgrade`, or `safe-install` run removes
the leftover tap and its trust entry. Homebrew allows
`no_autobump!` only in official taps, so the command removes that call from the
temporary copy. It only affects Homebrew's automatic version bumps.

After a verified install or upgrade, the command rewrites the cask's install receipt so it
names the cask's real tap instead of the temporary one. The receipt also records
the cask file's path in that tap and the commit it came from as `tap_git_head`.
The command changes only a receipt that still names its temporary tap and the
target version. Otherwise it leaves the receipt alone and prints a warning.

### Safety logic

A package is "safe to upgrade" when its publication date is older than the configured cutoff. For Homebrew/core formulae, this may be the newest available version or the latest safe intermediate version.

An upgrade is counted as successful only after the selected target version is
confirmed as installed.

A formula is also skipped when its runtime dependencies block it; see
[`brew safe-upgrade`](#brew-safe-upgrade).

Packages with unknown dates (custom taps, non-GHCR bottles, casks whose GitHub
lookup fails) are skipped. Use `brew safe-outdated --verbose` or
`brew safe-outdated --json` to see skipped `date_unknown` and `no_cutoff` items.
`brew safe-upgrade --dry-run` also shows skipped items.

## Development

Run the tests with:

```sh
mise run test
mise run check  # includes harmless subprocess and help checks under Homebrew
```

The formula installs the command wrappers in `bin/`. Homebrew builds their `--help`
output from their `#:` comment lines, which carry each command's parser help.
After changing a command's options or description, regenerate the wrappers:

```sh
mise run wrappers
```

Useful local command helpers:

```sh
mise run safe-outdated -- --verbose mise  # run safe-outdated from this working tree
mise run safe-upgrade -- --verbose mise   # run safe-upgrade --dry-run from this working tree
mise run safe-install -- --before=2026-08-01 mise  # run safe-install --dry-run
mise run tap:remote                       # tap from the GitHub remote
```

## Releases

Release tags must be lightweight tags. Create one with `git tag v<version>`; do not use `git tag -a`, `git tag -s`, `git tag -m`, or `cog bump --annotated`.

## License

MIT
