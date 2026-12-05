#!/usr/bin/env ruby
# frozen_string_literal: true

require "abstract_command"
require "system_command"
require "formula"

require_relative "../lib/safe/config"
require_relative "../lib/safe/resolver"
require_relative "../lib/safe/date_filter"
require_relative "../lib/safe/auto_update"
require_relative "../lib/safe/candidate_details"
require_relative "../lib/safe/help"
require_relative "../lib/safe/cask_upgrader"
require_relative "../lib/safe/homebrew_core_formula_upgrader"

module Homebrew
  module Cmd
    class SafeInstall < AbstractCommand
      cmd_args do
        description <<~EOS
          Install formulae and casks at the newest versions that pass the release date
          safety gate. Versions released too recently are skipped.

          The command also installs missing runtime dependencies and upgrades
          outdated ones at versions that pass the gate, even when they are not
          named. It marks the formulae it installs this way as dependencies, so
          `brew autoremove` can remove them once nothing needs them. A dependency
          without a passing version that meets the requirement makes the command use
          an older passing version or skip the formula.

          #{Safe::Help::CASK_DEPENDENCIES}

          #{Safe::Help::DATES}
        EOS
        flag   "--before=",
               description: "Cutoff: only install versions older than this (e.g. 7d, 30d, 2026-01-01)."
        switch "--formula", "--formulae",
               description: "Treat all named arguments as formulae."
        switch "--cask", "--casks",
               description: "Treat all named arguments as casks."
        switch "-n", "--dry-run",
               description: "Show what would be installed without installing."
        conflicts "--formula", "--cask"
        named_args [:formula, :cask], min: 1
      end

      def run
        Safe::AutoUpdate.run_if_needed!(runner: SystemCommand, brew_file: HOMEBREW_BREW_FILE, command: "safe-install")
        Safe::CaskUpgrader.cleanup_stale_temp_taps!(runner: SystemCommand, brew_file: HOMEBREW_BREW_FILE)

        config = Safe::Config.new
        validate_cutoff!(config)

        formulae, casks = named_formulae_and_casks
        installed = formulae.select(&:any_version_installed?) + casks.select(&:installed?)
        unless installed.empty?
          names = installed.map(&:full_name).join(", ")
          odie "Already installed: #{names}. Use `brew safe-upgrade` for installed formulae and casks."
        end
        disabled = casks.select(&:disabled?)
        odie "Disabled in Homebrew: #{disabled.map(&:full_name).join(", ")}." unless disabled.empty?

        candidates = Safe::Resolver.new(args: args, config: config).resolve_install(formulae, casks)
        safe = candidates.select(&:safe)
        blocked = candidates.select(&:blocked_dependencies)
        too_new = candidates.reject do |candidate|
          candidate.safe || candidate.blocked_dependencies || candidate.date_unknown || candidate.no_cutoff
        end
        unknown = candidates.select(&:date_unknown)
        no_cutoff = candidates.select(&:no_cutoff)

        if args.dry_run?
          print_candidates("Would install", safe)
          print_skipped(blocked, too_new, unknown, no_cutoff)
          return
        end

        if safe.empty?
          ohai "Nothing safe to install."
          print_skipped(blocked, too_new, unknown, no_cutoff)
          return
        end

        safe_formulae, safe_casks = safe.partition { |candidate| candidate.type == :formula }
        # Formulae first, so casks find their formula dependencies installed.
        formula_upgrader = Safe::HomebrewCoreFormulaUpgrader.new(runner: SystemCommand, brew_file: HOMEBREW_BREW_FILE)
        formula_result = formula_upgrader.install_or_upgrade_all(safe_formulae)
        cask_upgrader = Safe::CaskUpgrader.new(runner: SystemCommand, brew_file: HOMEBREW_BREW_FILE)
        cask_result = cask_upgrader.install_or_upgrade_all(safe_casks)
        done = formula_result.upgraded + cask_result.upgraded
        failures = formula_result.failures + cask_result.failures

        puts
        ohai "Summary"
        puts "Installed: #{done.count { |candidate| candidate.installed_version.nil? }}"
        upgraded_dependencies = done.count(&:installed_version)
        puts "Upgraded dependencies: #{upgraded_dependencies}" if upgraded_dependencies.positive?
        print_failures(failures)
        print_skipped(blocked, too_new, unknown, no_cutoff)

        raise failures.first.error if failures.any?
      rescue Safe::Config::ConfigError => e
        odie e.message
      end

      private

      # Without --formula or --cask, a name that is both a formula and a cask is a formula,
      # as in `brew install`.
      def named_formulae_and_casks
        return [[], args.named.to_casks] if args.cask?
        return [args.named.to_resolved_formulae, []] if args.formula?

        args.named.to_resolved_formulae_to_casks
      end

      def validate_cutoff!(config)
        before_value = args.before || config.global_before
        odie <<~EOS.chomp unless before_value || config.has_any_per_item_before?
          No safety cutoff configured. Set a global 'before' in ~/.config/brew-safe/config.yaml:

            before: "30d"

          Or pass --before=<duration> (e.g. --before=30d, --before=2026-01-01).
        EOS

        return unless before_value
        return if Safe::DateFilter.parse_cutoff(before_value)

        odie "Invalid --before value: #{before_value}. Supported: 7d, 30d, 6m, 1y, 2026-01-01, 2026-01-01T00:00:00Z"
      end

      def print_candidates(heading, candidates)
        if candidates.empty?
          ohai "Nothing safe to install."
          return
        end

        ohai heading
        candidates.each do |candidate|
          target_date = candidate.target_publication_date || candidate.publication_date
          latest = if candidate.target_version != candidate.latest_version
            "; latest: #{candidate.latest_version} released #{candidate.publication_date&.split("T")&.first}"
          else
            ""
          end
          puts "#{candidate.item.full_name} #{versions(candidate)} " \
               "(released #{target_date&.split("T")&.first}#{latest}#{Safe::CandidateDetails.required_by(candidate)})"
        end
      end

      def print_skipped(blocked, too_new, unknown, no_cutoff)
        print_blocked(blocked)
        print_skipped_group("Skipped (too new)", too_new)
        print_skipped_group("Skipped (date unknown)", unknown)
        print_skipped_group("Skipped (no cutoff configured)", no_cutoff)
      end

      def print_blocked(blocked)
        return if blocked.empty?

        puts
        ohai "Skipped (blocked by dependencies): #{blocked.size}"
        blocked.each do |candidate|
          required = candidate.required_by ? " (required by #{candidate.required_by.join(", ")})" : ""
          puts "  #{candidate.item.full_name} #{versions(candidate)}#{required} requires: " \
               "#{candidate.blocked_dependencies.join("; ")}"
        end
      end

      # "-> 1.2" for a named formula, "1.0 -> 1.2" for a dependency upgrade.
      def versions(candidate)
        [candidate.installed_version, "->", candidate.target_version].compact.join(" ")
      end

      def print_skipped_group(heading, candidates)
        return if candidates.empty?

        puts
        ohai "#{heading}: #{candidates.size}"
        candidates.each do |candidate|
          puts "  #{candidate.item.full_name} -> #{candidate.latest_version}"
        end
      end

      def print_failures(failures)
        return if failures.empty?

        puts
        ohai "Failed: #{failures.size}"
        failures.each do |failure|
          message = failure.error.message.to_s.gsub("\n", "\n    ")
          puts "  #{failure.candidate.item.full_name}: #{message}"
        end
      end
    end
  end
end
