# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.4.0] - 2026-12-05

### Added

- Install casks with `brew safe-install`, at the newest version that passes the release-age gate,
  with their gated dependencies. Name them like formulae; `--cask` and `--formula` select the type
  when a formula and a cask share a name. A cask that Homebrew has disabled is refused before
  anything is installed, and all commands skip disabled casks, so the dependencies of a cask
  Homebrew would refuse are not installed.

### Fixed

- Upgrade casks again in `brew safe-upgrade` on Homebrew 7.0.14 and later. Homebrew accepts only
  package names as arguments since then, so every cask upgrade failed with "Invalid cask name."
  The command now selects the cask file in its temporary tap by the tap-qualified name, such as
  `2h2d-co/safe-temp-<id>/ngrok`.
- Install the newest Homebrew cask file of the selected cask version when its checksums match the
  file that first carried that version. Cask upgrades installed that first file, which can be
  years old and use cask settings that Homebrew has deprecated or removed. The version's release
  date is still the date of that first file.
- Gate the dependencies of casks in `brew safe-upgrade`. When a cask declared a
  `depends_on formula:` or `depends_on cask:` dependency that was not installed, Homebrew installed
  it at its newest version, past the release-age gate. Such dependencies are now installed first,
  at versions that pass the gate, and casks the plan installs are marked as dependencies. Without
  a passing version, the cask is skipped as blocked by dependencies. `brew safe-outdated` lists
  them as installs.

## [0.3.0] - 2026-11-10

### Changed

- Install missing runtime dependencies and upgrade outdated ones in `brew safe-upgrade` and
  `brew safe-install`, at versions that pass the release-age gate. Previously a formula whose
  new bottle needs a dependency that is not installed, such as git needing curl, was skipped
  as blocked by dependencies until the dependency was installed by hand. An outdated
  dependency that was not named is now upgraded too. New dependencies are installed with
  `--as-dependency`, so `brew autoremove` can remove them once nothing needs them.
  `brew safe-outdated` lists these installs and upgrades with the formulae that require them.

### Fixed

- Install older Homebrew/core formula versions again in `brew safe-upgrade` and
  `brew safe-install`. Homebrew refuses formula file paths as package arguments, so every
  upgrade or install that needed a version older than the newest failed with "No available
  formula". The commands now install such a version through Homebrew's own install steps
  instead of `brew install <path>`. An upgraded formula keeps its installed-on-request status.

## [0.2.7] - 2026-11-04

### Fixed

- Record the cask's real tap in its install receipt after `brew safe-upgrade`. The receipt
  named the deleted temporary tap, so Homebrew found the cask only through its fallback for
  missing taps. The receipt now names the cask's tap, the tap path of its cask file, and the
  homebrew-cask commit it came from. A receipt that does not match the upgrade is left
  unchanged with a warning.

## [0.2.6] - 2026-11-04

### Fixed

- Upgrade casks that declare `no_autobump!`, such as the Nerd Font casks, in `brew safe-upgrade`.
  Homebrew allows that call only in official taps, so loading the cask from the temporary tap
  failed. The temporary copy now omits the call, which only affects Homebrew's automatic
  version bumps.
- Trust the temporary cask tap with `brew trust` for the duration of the upgrade and untrust it
  afterwards, instead of setting the deprecated `HOMEBREW_NO_REQUIRE_TAP_TRUST`. This removes
  the deprecation warning from every cask upgrade.
- Remove stale temporary tap trust entries in `brew safe-outdated`, `brew safe-upgrade`, and
  `brew safe-install`. An interrupted cask upgrade could leave its temporary tap trusted after
  the tap was gone.

## [0.2.5] - 2026-10-22

### Fixed

- Show the full help, with every option, for `brew safe-outdated`, `brew safe-upgrade`, and
  `brew safe-install` when they are installed from the formula. Previously Homebrew showed
  only a one-line description.
- Explain in `brew safe-outdated --help` and `brew safe-upgrade --help` how the release-age
  gate works: where the cutoff comes from and its formats, where release dates come from,
  how runtime dependencies can block an upgrade, and which upgrades are skipped.
- Mark the formula and cask arguments as optional in the usage line.
- Make `brew safe-upgrade --verbose` work. It lists the planned upgrades with release dates and
  ages before running them, shows release dates for upgrades skipped as too new, and passes
  `--verbose` to the Homebrew commands it runs. Previously the flag had no effect, and it was
  dropped when Homebrew auto-updated first.

## [0.2.4] - 2026-10-21

### Fixed

- Check runtime dependencies in `safe-install` before installing. A formula that needs an
  uninstalled dependency not named in the same command falls back to an older safe version
  whose dependencies are met, or is reported as blocked by dependencies instead of failing
  during installation.

## [0.2.3] - 2026-10-21

### Fixed

- Check formula runtime dependencies in `safe-outdated` and `safe-upgrade` before listing an
  upgrade as safe. A formula whose target needs a dependency that is not installed, or one
  newer than its installed version or safe target, falls back to an older safe version
  whose dependencies are met. Otherwise it is reported as blocked by dependencies and
  `safe-upgrade` does not attempt it.

## [0.2.2] - 2026-09-08

### Fixed

- Use Homebrew's current subprocess API for auto-update, formula installs and upgrades,
  and cask upgrades instead of calling the removed command-instance `safe_system` helper.

### Security

- Require repository-wide code ownership and place credentialed GitHub release creation behind the
  tag-restricted release environment.
- Update GitHub-owned checkout and artifact-attestation actions to their current pinned releases.
- Require an exact HTTPS `ghcr.io` bottle root before deriving GHCR repository paths.

## [0.2.1] - 2026-08-10

### Fixed

- Run release automation with a mise version compatible with the checked-in lockfile.

## [0.2.0] - 2026-08-10

### Added

- Add `brew safe-install` for installing release-age-gated Homebrew/core formula versions.

### Fixed

- Prevent formula upgrades from bypassing the safety gate by installing a too-new dependency.
- Refresh Homebrew's in-process package state after each dependency or target installation.
- Verify each selected target version before including it in the upgrade summary.
