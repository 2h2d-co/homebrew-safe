# frozen_string_literal: true

require "minitest/autorun"
require "safe/dependency_plan"

class DependencyPlanTest < Minitest::Test
  Candidate = Struct.new(
    :item, :type, :installed_version, :target_version, :latest_version, :target_publication_date,
    :safe, :date_unknown, :no_cutoff, :upgrade_commit_sha, :upgrade_source_path, :blocked_dependencies,
    :required_by,
    keyword_init: true,
  )
  Item = Struct.new(:full_name)
  VersionRef = Struct.new(:version, :publication_date, :commit_sha, :path, keyword_init: true)
  Requirement = Safe::DependencyPlan::Requirement

  def test_keeps_upgrades_whose_dependencies_are_installed
    jq = formula("jq", installed: "1.7", target: "1.8")

    plan(requirements: {}).apply([jq])

    assert jq.safe
    assert_nil jq.blocked_dependencies
  end

  def test_blocks_upgrade_needing_an_uninstalled_dependency_and_its_dependents
    krb5 = formula("krb5", installed: "1.22.2", target: "1.22.2_2")
    libpq = formula("libpq", installed: "18.6", target: "18.6_1")
    requirements = {
      ["krb5", "1.22.2_2"] => [requirement("openssl@4", "4.0.3")],
      ["libpq", "18.6_1"] => [requirement("openssl@4", "4.0.3"), requirement("krb5", "1.22.2_2", installed: "1.22.2")],
    }

    plan(requirements:).apply([krb5, libpq])

    refute krb5.safe
    assert_equal ["openssl@4 >= 4.0.3 (not installed)"], krb5.blocked_dependencies
    refute libpq.safe
    assert_equal [
      "openssl@4 >= 4.0.3 (not installed)",
      "krb5 >= 1.22.2_2 (installed 1.22.2, upgrade blocked)",
    ], libpq.blocked_dependencies
  end

  def test_keeps_upgrade_whose_dependency_is_satisfied_by_a_planned_upgrade
    openssl = formula("openssl@3", installed: "3.6.1", target: "3.6.3")
    curl = formula("curl", installed: "8.1", target: "8.2")
    requirements = { ["curl", "8.2"] => [requirement("openssl@3", "3.6.2", installed: "3.6.1")] }

    plan(requirements:).apply([openssl, curl])

    assert openssl.safe
    assert curl.safe
  end

  def test_named_installs_satisfy_each_others_dependencies
    usage = formula("usage", installed: nil, target: "2.1")
    mise = formula("mise", installed: nil, target: "2026.10.1")
    node = formula("node", installed: nil, target: "24.1")
    requirements = {
      ["mise", "2026.10.1"] => [requirement("usage", "2.0")],
      ["node", "24.1"] => [requirement("simdjson", "4.0")],
    }

    plan(requirements:).apply([usage, mise, node])

    assert usage.safe
    assert mise.safe
    refute node.safe
    assert_equal ["simdjson >= 4.0 (not installed)"], node.blocked_dependencies
  end

  def test_blocks_upgrade_when_planned_dependency_target_is_below_the_minimum
    openssl = formula("openssl@3", installed: "3.6.1", target: "3.6.2", latest: "3.6.3")
    curl = formula("curl", installed: "8.1", target: "8.2")
    requirements = { ["curl", "8.2"] => [requirement("openssl@3", "3.6.3", installed: "3.6.1")] }

    plan(requirements:).apply([openssl, curl])

    assert openssl.safe
    refute curl.safe
    assert_equal ["openssl@3 >= 3.6.3 (installed 3.6.1, safe target 3.6.2)"], curl.blocked_dependencies
  end

  def test_reports_a_too_new_dependency_upgrade
    libunistring = formula("libunistring", installed: "1.4.2", target: nil, latest: "1.5", safe: false)
    wget = formula("wget", installed: "1.24", target: "1.25")
    requirements = { ["wget", "1.25"] => [requirement("libunistring", "1.5", installed: "1.4.2")] }

    plan(requirements:).apply([libunistring, wget])

    assert_equal ["libunistring >= 1.5 (installed 1.4.2, upgrade too new)"], wget.blocked_dependencies
  end

  def test_falls_back_to_an_older_safe_target_whose_dependencies_are_installed
    krb5 = formula("krb5", installed: "1.22.2", target: "1.22.2_2")
    requirements = {
      ["krb5", "1.22.2_2"] => [requirement("openssl@4", "4.0.3")],
      ["krb5", "1.22.2_1"] => [],
    }
    older = VersionRef.new(version: "1.22.2_1", publication_date: "2026-09-01T00:00:00Z", commit_sha: "abc", path: "Formula/k/krb5.rb")

    plan(requirements:, older_targets: { "krb5" => [older] }).apply([krb5])

    assert krb5.safe
    assert_nil krb5.blocked_dependencies
    assert_equal "1.22.2_1", krb5.target_version
    assert_equal "2026-09-01T00:00:00Z", krb5.target_publication_date
    assert_equal "abc", krb5.upgrade_commit_sha
    assert_equal "Formula/k/krb5.rb", krb5.upgrade_source_path
  end

  def test_reports_the_newest_safe_target_when_every_fallback_is_blocked
    krb5 = formula("krb5", installed: "1.22.2", target: "1.22.2_2")
    requirements = {
      ["krb5", "1.22.2_2"] => [requirement("openssl@4", "4.0.3")],
      ["krb5", "1.22.2_1"] => [requirement("openssl@4", "4.0.0")],
    }
    older = VersionRef.new(version: "1.22.2_1", publication_date: "2026-09-01T00:00:00Z", commit_sha: "abc", path: "Formula/k/krb5.rb")

    plan(requirements:, older_targets: { "krb5" => [older] }).apply([krb5])

    refute krb5.safe
    assert_equal "1.22.2_2", krb5.target_version
    assert_nil krb5.upgrade_commit_sha
    assert_equal ["openssl@4 >= 4.0.3 (not installed)"], krb5.blocked_dependencies
  end

  def test_dependent_falls_back_when_its_dependency_falls_back
    openssl = formula("openssl@3", installed: "3.6.1", target: "3.6.3")
    curl = formula("curl", installed: "8.1", target: "8.2")
    requirements = {
      ["openssl@3", "3.6.3"] => [requirement("zlib", "1.4")],
      ["openssl@3", "3.6.2"] => [],
      ["curl", "8.2"] => [requirement("openssl@3", "3.6.3", installed: "3.6.1")],
      ["curl", "8.1.5"] => [requirement("openssl@3", "3.6.2", installed: "3.6.1")],
    }
    older_targets = {
      "openssl@3" => [VersionRef.new(version: "3.6.2")],
      "curl" => [VersionRef.new(version: "8.1.5")],
    }

    plan(requirements:, older_targets:).apply([openssl, curl])

    assert openssl.safe
    assert_equal "3.6.2", openssl.target_version
    assert curl.safe
    assert_equal "8.1.5", curl.target_version
  end

  def test_requires_the_latest_dependency_version_when_the_bottle_records_no_minimum
    openssl = formula("openssl@3", installed: "3.6.1", target: "3.6.2", latest: "3.6.3")
    curl = formula("curl", installed: "8.1", target: "8.2")
    requirements = { ["curl", "8.2"] => [requirement("openssl@3", nil, installed: "3.6.1")] }

    plan(requirements:).apply([openssl, curl])

    assert_equal ["openssl@3 (latest version) (installed 3.6.1, safe target 3.6.2)"], curl.blocked_dependencies
  end

  def test_blocks_upgrade_when_the_dependency_check_fails
    jq = formula("jq", installed: "1.7", target: "1.8")

    plan(requirements: {}, failures: { "jq" => "manifest unavailable" }).apply([jq])

    refute jq.safe
    assert_equal ["dependency check failed: manifest unavailable"], jq.blocked_dependencies
  end

  def test_installs_missing_dependencies_with_safe_targets_before_their_dependent
    git = formula("git", installed: "2.56.0_1", target: "2.56.0_2")
    brotli = formula("brotli", installed: nil, target: "1.2.1")
    curl = formula("curl", installed: nil, target: "8.23.0")
    requirements = {
      ["git", "2.56.0_2"] => [requirement("brotli", "1.2.1"), requirement("curl", "8.23.0")],
      ["curl", "8.23.0"] => [requirement("brotli", "1.2.1")],
    }
    lookups = []

    result = plan(requirements:, dependencies: { "brotli" => brotli, "curl" => curl }, lookups:).apply([git])

    assert_equal %w[brotli curl git], result.map { |candidate| candidate.item.full_name }
    assert git.safe
    assert brotli.safe
    assert curl.safe
    assert_nil git.required_by
    assert_equal %w[git curl], brotli.required_by
    assert_equal %w[git], curl.required_by
    assert_equal %w[brotli curl], lookups
  end

  def test_upgrades_an_outdated_dependency_that_was_not_named
    openssl = formula("openssl@3", installed: "3.6.1", target: "3.6.3")
    curl = formula("curl", installed: "8.1", target: "8.2")
    requirements = { ["curl", "8.2"] => [requirement("openssl@3", "3.6.2", installed: "3.6.1")] }

    result = plan(requirements:, dependencies: { "openssl@3" => openssl }).apply([curl])

    assert_equal [openssl, curl], result
    assert openssl.safe
    assert curl.safe
    assert_equal %w[curl], openssl.required_by
  end

  def test_blocks_upgrade_when_a_missing_dependency_is_too_new_and_omits_the_dependency
    git = formula("git", installed: "2.56.0_1", target: "2.56.0_2")
    curl = formula("curl", installed: nil, target: nil, latest: "8.23.0", safe: false)
    requirements = { ["git", "2.56.0_2"] => [requirement("curl", "8.23.0")] }

    result = plan(requirements:, dependencies: { "curl" => curl }).apply([git])

    assert_equal [git], result
    refute git.safe
    assert_equal ["curl >= 8.23.0 (not installed, install too new)"], git.blocked_dependencies
  end

  def test_drops_a_missing_dependency_when_its_dependent_falls_back_to_a_target_without_it
    git = formula("git", installed: "2.55.0", target: "2.56.0_2")
    curl = formula("curl", installed: nil, target: "8.20.0", latest: "8.23.0")
    requirements = {
      ["git", "2.56.0_2"] => [requirement("curl", "8.23.0")],
      ["git", "2.56.0"] => [],
    }
    older_targets = { "git" => [VersionRef.new(version: "2.56.0")] }

    result = plan(requirements:, older_targets:, dependencies: { "curl" => curl }).apply([git])

    assert_equal [git], result
    assert git.safe
    assert_equal "2.56.0", git.target_version
  end

  def test_lists_a_blocked_missing_dependency_with_the_formula_it_blocks
    git = formula("git", installed: "2.56.0_1", target: "2.56.0_2")
    curl = formula("curl", installed: nil, target: "8.23.0")
    libssh2 = formula("libssh2", installed: nil, target: nil, latest: "1.11.1_7", safe: false)
    requirements = {
      ["git", "2.56.0_2"] => [requirement("curl", "8.23.0")],
      ["curl", "8.23.0"] => [requirement("libssh2", "1.11.1_7")],
    }

    result = plan(requirements:, dependencies: { "curl" => curl, "libssh2" => libssh2 }).apply([git])

    assert_equal [curl, git], result
    refute git.safe
    assert_equal ["curl >= 8.23.0 (not installed, install blocked)"], git.blocked_dependencies
    refute curl.safe
    assert_equal %w[git], curl.required_by
    assert_equal ["libssh2 >= 1.11.1_7 (not installed, install too new)"], curl.blocked_dependencies
  end

  def test_ignores_unsafe_candidates
    too_new = formula("jq", installed: "1.7", target: nil, latest: "1.8", safe: false)
    too_new_cask = cask("firefox", installed: "140.0", target: nil, latest: "141.0", safe: false)

    plan(requirements: {}, failures: { "firefox" => "unexpected", "jq" => "unexpected" }).apply([too_new, too_new_cask])

    assert_nil too_new.blocked_dependencies
    assert_nil too_new_cask.blocked_dependencies
  end

  def test_installs_a_missing_formula_dependency_of_a_cask_first
    displaycal = cask("displaycal", installed: nil, target: "3.9.17")
    argyll = formula("argyll-cms", installed: nil, target: "3.4.1")
    requirements = { ["displaycal", "3.9.17"] => [any_version("argyll-cms")] }

    result = plan(requirements:, dependencies: { [:formula, "argyll-cms"] => argyll }).apply([displaycal])

    assert_equal [argyll, displaycal], result
    assert displaycal.safe
    assert_equal %w[displaycal], argyll.required_by
  end

  def test_any_version_requirement_accepts_an_older_safe_dependency_target
    displaycal = cask("displaycal", installed: nil, target: "3.9.17")
    argyll = formula("argyll-cms", installed: nil, target: "3.4.0", latest: "3.4.1")
    requirements = { ["displaycal", "3.9.17"] => [any_version("argyll-cms")] }

    plan(requirements:, dependencies: { [:formula, "argyll-cms"] => argyll }).apply([displaycal])

    assert displaycal.safe
  end

  def test_installs_a_missing_cask_dependency_and_its_formula_dependency_before_the_cask
    distroav = cask("distroav", installed: nil, target: "6.1.1")
    libndi = cask("libndi", installed: nil, target: "6.2.0")
    zstd = formula("zstd", installed: nil, target: "1.5.7")
    requirements = {
      ["distroav", "6.1.1"] => [any_version("libndi", type: :cask)],
      ["libndi", "6.2.0"] => [any_version("zstd")],
    }
    dependencies = { [:cask, "libndi"] => libndi, [:formula, "zstd"] => zstd }

    result = plan(requirements:, dependencies:).apply([distroav])

    assert_equal [libndi, zstd, distroav], result
    assert [distroav, libndi, zstd].all?(&:safe)
    assert_equal %w[distroav], libndi.required_by
    assert_equal %w[libndi], zstd.required_by
  end

  def test_blocks_a_cask_whose_cask_dependency_is_too_new_without_installing_it
    distroav = cask("distroav", installed: nil, target: "6.1.1")
    libndi = cask("libndi", installed: nil, target: nil, latest: "6.2.0", safe: false)
    requirements = { ["distroav", "6.1.1"] => [any_version("libndi", type: :cask)] }

    result = plan(requirements:, dependencies: { [:cask, "libndi"] => libndi }).apply([distroav])

    assert_equal [distroav], result
    refute distroav.safe
    assert_equal ["cask libndi (not installed, install too new)"], distroav.blocked_dependencies
  end

  def test_blocks_a_cask_whose_dependency_check_fails
    app = cask("example", installed: "1.0", target: "1.1")

    plan(requirements: {}, failures: { "example" => "cannot read `depends_on formula:`" }).apply([app])

    refute app.safe
    assert_equal ["dependency check failed: cannot read `depends_on formula:`"], app.blocked_dependencies
  end

  def test_a_cask_does_not_satisfy_a_formula_dependency_with_the_same_name
    wireshark_app = cask("wireshark", installed: nil, target: "4.6.2")
    wireshark = formula("wireshark", installed: nil, target: "4.6.2")
    requirements = { ["wireshark", "4.6.2"] => [any_version("wireshark")] }
    lookups = []

    result = plan(requirements:, dependencies: { [:formula, "wireshark"] => wireshark }, lookups:).apply([wireshark_app])

    assert_equal [wireshark, wireshark_app], result
    assert_equal %w[wireshark], lookups
    assert_equal %w[wireshark], wireshark.required_by
  end

  private

  def formula(name, installed:, target:, latest: target, safe: true)
    Candidate.new(
      item: Item.new(name),
      type: :formula,
      installed_version: installed,
      target_version: target,
      latest_version: latest,
      safe: safe,
      date_unknown: false,
      no_cutoff: false,
    )
  end

  def cask(name, installed:, target:, latest: target, safe: true)
    candidate = formula(name, installed:, target:, latest:, safe:)
    candidate.type = :cask
    candidate
  end

  def requirement(name, minimum, installed: nil)
    Requirement.new(name: name, minimum_version: minimum, installed_version: installed)
  end

  def any_version(name, type: :formula)
    Requirement.new(name: name, type: type, any_version: true)
  end

  def plan(requirements:, older_targets: {}, failures: {}, dependencies: {}, lookups: [])
    remaining = older_targets.transform_values(&:dup)
    Safe::DependencyPlan.new(
      requirements_for: lambda { |candidate|
        name = candidate.item.full_name
        raise failures[name] if failures.key?(name)

        requirements.fetch([name, candidate.target_version], [])
      },
      next_target: ->(candidate) { remaining.fetch(candidate.item.full_name, []).shift },
      version_satisfies: ->(target, minimum) { Gem::Version.new(target.tr("_", ".")) >= Gem::Version.new(minimum.tr("_", ".")) },
      dependency_candidate: lambda { |requirement|
        lookups << requirement.name
        dependencies[[requirement.type || :formula, requirement.name]] || dependencies[requirement.name]
      },
    )
  end
end
