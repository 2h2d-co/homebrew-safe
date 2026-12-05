# frozen_string_literal: true

require "set"
require_relative "config"
require_relative "date_filter"
require_relative "ghcr_client"
require_relative "cask_history"
require_relative "version_info"
require_relative "formula_history"
require_relative "dependency_plan"
require_relative "formula_dependencies"
require_relative "cask_dependencies"

module Safe
  class Resolver
    Candidate = Struct.new(
      :item, :type, :installed_version, :target_version, :latest_version,
      :target_publication_date, :publication_date, :before_value, :cutoff, :safe, :date_unknown, :no_cutoff,
      :upgrade_commit_sha, :upgrade_source_path, :upgrade_source_content, :blocked_dependencies,
      # Names of the formulae that need this candidate when the dependency plan added it.
      :required_by,
      keyword_init: true,
    )

    def initialize(args:, config:)
      @args = args
      @config = config
      @formula_history = Safe::FormulaHistory.new
      @intermediate_targets = {}.compare_by_identity
    end

    # Returns Array[Candidate]. Missing or outdated dependencies with safe targets
    # are added as install or upgrade candidates. Upgrades whose dependencies no
    # planned candidate satisfies fall back to older safe formula targets or are
    # marked blocked.
    def resolve
      apply_dependency_plan(resolve_candidates)
    end

    # Like resolve, for formulae and casks that are not installed.
    def resolve_install(formulae, casks)
      apply_dependency_plan(resolve_formulae(formulae, mode: :install) + resolve_casks(casks, mode: :install))
    end

    private

    def resolve_candidates
      candidates = []

      if @args.formula?
        candidates.concat(resolve_formulae)
      elsif @args.cask?
        candidates.concat(resolve_casks)
      elsif @args.named.present?
        # Mixed named args: partition into formulae and casks
        formulae, casks = @args.named.to_resolved_formulae_to_casks
        candidates.concat(resolve_formulae(formulae))
        candidates.concat(resolve_casks(casks))
      else
        candidates.concat(resolve_formulae)
        candidates.concat(resolve_casks)
      end

      candidates
    end

    def apply_dependency_plan(candidates)
      return candidates unless candidates.any?(&:safe)

      Safe::DependencyPlan.new(
        requirements_for: method(:requirements_for),
        next_target: method(:next_intermediate_target),
        version_satisfies: ->(target, minimum) { PkgVersion.parse(target) >= PkgVersion.parse(minimum) },
        dependency_candidate: method(:dependency_candidate),
      ).apply(candidates)
    end

    # A formula target's runtime dependencies come from its bottle. A cask target's come
    # from the `depends_on` stanzas of the cask file that would be installed.
    def requirements_for(candidate)
      if candidate.type == :cask
        content = candidate.upgrade_source_content.to_s
        raise "the cask file of #{candidate.item.full_name} #{candidate.target_version} is unknown" if content.empty?

        return Safe::CaskDependencies.unsatisfied(content)
      end

      Safe::FormulaDependencies.unsatisfied(Safe::FormulaDependencies.target_formula(candidate, history: @formula_history))
    end

    # An install candidate for a missing dependency, or an upgrade candidate for an
    # outdated, unpinned formula. Nil when the installed dependency has no upgrade.
    def dependency_candidate(requirement)
      if requirement.type == :cask
        require "cask/cask_loader"

        return resolve_casks([Cask::CaskLoader.load(requirement.name)], mode: :install).first
      end

      formula = Formulary.factory(requirement.name)
      mode = formula.any_version_installed? ? :upgrade : :install
      resolve_formulae([formula], mode:).first
    end

    # Walks safe intermediate versions newest first, continuing from the candidate's current target.
    # A cask has no fallback: an older cask version rarely has fewer dependencies.
    def next_intermediate_target(candidate)
      return nil if candidate.type == :cask

      targets = @intermediate_targets[candidate] ||= @formula_history.safe_intermediates(
        formula: candidate.item,
        installed_versions: installed_versions(candidate.installed_version),
        latest_version: candidate.latest_version,
        cutoff: candidate.cutoff,
      )
      targets.next
    rescue StopIteration
      nil
    end

    def resolve_formulae(formulae = nil, mode: :upgrade)
      formulae ||= if @args.named.present? && @args.formula?
        @args.named.to_resolved_formulae
      else
        Formula.installed
      end

      formulae = formulae.select { |f| f.outdated? }.reject { |f| f.pinned? } if mode == :upgrade

      formulae.filter_map do |f|
        if f.head? && !f.stable
          Homebrew.opoo "#{f.full_name}: HEAD-only install, skipping"
          next
        end

        latest = f.latest_formula
        latest_version = latest.pkg_version.to_s
        installed_version = Safe::VersionInfo.formula_installed_version(f) if mode == :upgrade

        cli_before = @args.before
        before_value = @config.resolve_before(type: :formula, full_name: f.full_name, cli_before: cli_before)

        publication_date = Safe::GhcrClient.publication_date(latest)
        date_unknown = publication_date.nil?

        cutoff = before_value ? Safe::DateFilter.parse_cutoff(before_value) : nil
        if before_value && cutoff.nil?
          Homebrew.opoo "#{f.full_name}: invalid 'before' value '#{before_value}', skipping"
          next
        end
        no_cutoff = cutoff.nil? && !date_unknown

        candidate = Candidate.new(
          item: f,
          type: :formula,
          installed_version: installed_version,
          latest_version: latest_version,
          publication_date: publication_date,
          before_value: before_value,
          cutoff: cutoff,
          safe: false,
          date_unknown: date_unknown,
          no_cutoff: no_cutoff,
        )

        if date_unknown || cutoff.nil?
          # Not evaluable.
        elsif Safe::DateFilter.safe?(publication_date, cutoff)
          candidate.target_version = latest_version
          candidate.target_publication_date = publication_date
          candidate.safe = true
        elsif (historical_target = next_intermediate_target(candidate))
          candidate.target_version = historical_target.version
          candidate.target_publication_date = historical_target.publication_date
          candidate.upgrade_commit_sha = historical_target.commit_sha
          candidate.upgrade_source_path = historical_target.path
          candidate.safe = true
        end

        candidate
      end
    end

    def resolve_casks(casks = nil, mode: :upgrade)
      require "cask/caskroom"

      casks ||= if @args.named.present? && @args.cask?
        @args.named.to_casks
      else
        Cask::Caskroom.casks
      end

      results = []
      seen = Set.new
      history = Safe::CaskHistory.new
      selected = (mode == :upgrade ? outdated_casks(casks) : casks).reject { |c| disabled_cask?(c) }

      selected.each do |c|
        if history.rate_limited?
          Homebrew.opoo "GitHub API rate limited. Authenticate with `gh auth login` or set HOMEBREW_GITHUB_API_TOKEN to continue cask date lookups."
          break
        end

        seen << c

        installed_version = c.installed_version.to_s if mode == :upgrade
        latest_version = c.version.to_s

        cli_before = @args.before
        before_value = @config.resolve_before(type: :cask, full_name: c.full_name, cli_before: cli_before)

        cutoff = before_value ? Safe::DateFilter.parse_cutoff(before_value) : nil
        if before_value && cutoff.nil?
          Homebrew.opoo "#{c.full_name}: invalid 'before' value '#{before_value}', skipping"
          next
        end

        resolution = history.resolve(
          cask: c,
          installed_versions: [installed_version].compact,
          latest_version: latest_version,
          cutoff: cutoff,
        )
        latest_ref = resolution.latest_ref
        target_ref = resolution.target_ref

        publication_date = latest_ref&.publication_date
        is_safe = !target_ref.nil?
        date_unknown = publication_date.nil? && !is_safe
        no_cutoff = cutoff.nil? && !date_unknown

        results << Candidate.new(
          item: c,
          type: :cask,
          installed_version: installed_version,
          target_version: target_ref&.version,
          latest_version: latest_version,
          target_publication_date: target_ref&.publication_date,
          publication_date: publication_date,
          before_value: before_value,
          cutoff: cutoff,
          safe: is_safe,
          date_unknown: date_unknown,
          no_cutoff: no_cutoff,
          upgrade_commit_sha: target_ref&.commit_sha,
          upgrade_source_path: target_ref&.path,
          upgrade_source_content: target_ref&.content,
        )
      end

      # Collect remaining casks after rate limit as date_unknown
      if history.rate_limited?
        selected.reject { |c| seen.include?(c) }.each do |c|
          results << Candidate.new(
            item: c,
            type: :cask,
            installed_version: (c.installed_version.to_s if mode == :upgrade),
            target_version: nil,
            latest_version: c.version.to_s,
            target_publication_date: nil,
            publication_date: nil,
            before_value: nil,
            cutoff: nil,
            safe: false,
            date_unknown: true,
            no_cutoff: false,
            upgrade_commit_sha: nil,
            upgrade_source_path: nil,
            upgrade_source_content: nil,
          )
        end
      end

      results
    end

    # Homebrew refuses to install or upgrade a disabled cask, so planning it, or the
    # dependencies of a cask that needs it, would install packages for nothing.
    def disabled_cask?(cask)
      return false unless cask.disabled?

      Homebrew.opoo "#{cask.full_name} has been disabled in Homebrew, skipping"
      true
    end

    def outdated_casks(casks)
      greedy = @args.respond_to?(:greedy?) ? @args.greedy? : false
      greedy_latest = @args.respond_to?(:greedy_latest?) ? @args.greedy_latest? : false
      greedy_auto_updates = @args.respond_to?(:greedy_auto_updates?) ? @args.greedy_auto_updates? : false

      casks.select do |c|
        c.outdated?(greedy: greedy, greedy_latest: greedy_latest, greedy_auto_updates: greedy_auto_updates)
      end
    end

    def installed_versions(installed_version)
      installed_version.to_s.split(",").map(&:strip).reject(&:empty?)
    end
  end
end
