#!/usr/bin/env ruby
# frozen_string_literal: true

# Generated from cmd/safe-install.rb by `mise run wrappers`. Do not edit.
#:  * `safe-install` [<options>] <formula>|<cask> [...]
#:
#:  Install formulae and casks at the newest versions that pass the release date
#:  safety gate. Versions released too recently are skipped.
#:
#:  The command also installs missing runtime dependencies and upgrades
#:  outdated ones at versions that pass the gate, even when they are not
#:  named. It marks the formulae it installs this way as dependencies, so
#:  `brew autoremove` can remove them once nothing needs them. A dependency
#:  without a passing version that meets the requirement makes the command use
#:  an older passing version or skip the formula.
#:
#:  A cask's `depends_on formula:` and `depends_on cask:` dependencies that are not
#:  installed are installed first, at versions that pass the gate. Without a passing
#:  version, the cask is skipped as blocked by dependencies. Homebrew still installs
#:  a missing unpacking tool that a download needs, such as `unar`, at its current
#:  version.
#:
#:  A formula's date is when its bottle was published to GHCR. A cask's date is
#:  when the oldest GitHub-verified Homebrew commit that carries the version was
#:  made. Unsigned commits are skipped, so the date can be later than the version
#:  bump. Cask lookups use the GitHub API, so authenticate with `gh auth login`
#:  or set `HOMEBREW_GITHUB_API_TOKEN` to avoid rate limits.
#:
#:        --before                     Cutoff: only install versions older than this
#:                                     (e.g. 7d, 30d, 2026-01-01).
#:        --formula, --formulae        Treat all named arguments as formulae.
#:        --cask, --casks              Treat all named arguments as casks.
#:    -n, --dry-run                    Show what would be installed without
#:                                     installing.
#:    -d, --debug                      Display any debugging information.
#:    -q, --quiet                      Make some output more quiet.
#:    -v, --verbose                    Make some output more verbose.
#:    -h, --help                       Show this message.
require File.expand_path("../libexec/cmd/safe-install", __dir__)
Homebrew::Cmd::SafeInstall.new.run
