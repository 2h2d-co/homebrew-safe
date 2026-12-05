# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "pathname"
require "safe/cask_upgrader"

class CaskUpgraderTest < Minitest::Test
  Candidate = Struct.new(
    :item,
    :type,
    :installed_version,
    :required_by,
    :target_version,
    :latest_version,
    :upgrade_source_path,
    :upgrade_source_content,
    :upgrade_commit_sha,
    keyword_init: true,
  )
  Item = Struct.new(:full_name, :tap, :token)
  FakeTap = Struct.new(:name, :path)

  class FakeRunner
    attr_reader :calls, :observed_cask_content
    attr_writer :tap_directory

    def initialize(fail_on: nil, &on_command)
      @calls = []
      @fail_on = fail_on
      @on_command = on_command
    end

    def run!(executable, args:, env:, print_stdout:, print_stderr:)
      raise "Command errors must remain visible" unless print_stderr

      command = args.first
      raise "#{command} output must remain visible" if %w[install upgrade].include?(command) && !print_stdout

      @calls << [env, executable, *args]
      @observed_cask_content = cask_file(args.last).read if %w[install upgrade].include?(command)
      @on_command&.call(command, args)
      raise "#{command} failed" if command == @fail_on
    end

    # Finds the file Homebrew loads for a tap-qualified cask name.
    def cask_file(cask_ref)
      user, repository, token = cask_ref.split("/")
      Pathname(Dir.glob(File.join(@tap_directory.to_s, user, "homebrew-#{repository}", "Casks", "**", "#{token}.rb")).fetch(0))
    end

    def commands
      @calls.map { |_env, _executable, *args| args }
    end
  end

  NGROK_CASK = "cask \"ngrok\" do\nend\n"

  def candidate(content: NGROK_CASK, installed: "3.39.9")
    Candidate.new(
      item: Item.new("ngrok", nil, "ngrok"),
      type: :cask,
      installed_version: installed,
      target_version: "3.39.10",
      latest_version: "3.39.11",
      upgrade_source_path: "Casks/n/ngrok.rb",
      upgrade_source_content: content,
    )
  end

  def cask_candidate(token, version)
    Candidate.new(
      item: Item.new(token, nil, token),
      type: :cask,
      target_version: version,
      latest_version: version,
      upgrade_source_path: "Casks/#{token[0]}/#{token}.rb",
      upgrade_source_content: "cask \"#{token}\" do\nend\n",
    )
  end

  # Records receipt updates in the runner's call log so tests can check their order.
  def recording_receipt_updater(runner)
    lambda do |candidate, from_tap|
      runner.calls << [{}, nil, "retarget-receipt", candidate.item.full_name, from_tap]
    end
  end

  def upgrader(runner, dir, installed: "3.39.10", verbose: false, receipt_updater: recording_receipt_updater(runner),
               dependency_checker: nil)
    runner.tap_directory = dir if runner.respond_to?(:tap_directory=)
    Safe::CaskUpgrader.new(
      runner: runner,
      brew_file: "/opt/homebrew/bin/brew",
      tap_directory: Pathname(dir),
      installed_versions: ->(_candidate) { [installed] },
      receipt_updater: receipt_updater,
      dependency_checker: dependency_checker,
      verbose: verbose,
    )
  end

  def test_successful_upgrade_retargets_the_receipt_before_untrusting
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new
      upgrader(runner, dir).upgrade!(candidate)

      trust, upgrade, receipt, untrust = runner.commands
      tap_name = trust.last
      assert_equal "upgrade", upgrade.first
      assert_equal ["retarget-receipt", "ngrok", tap_name], receipt
      assert_equal ["untrust", "--tap", tap_name], untrust
    end
  end

  def test_failed_upgrade_or_verification_leaves_the_receipt_alone
    Dir.mktmpdir do |dir|
      failed_upgrade = FakeRunner.new(fail_on: "upgrade")
      assert_raises(RuntimeError) { upgrader(failed_upgrade, dir).upgrade!(candidate) }
      assert_equal %w[trust upgrade untrust], failed_upgrade.commands.map(&:first)

      wrong_version = FakeRunner.new
      assert_raises(Safe::CaskUpgrader::UpgradeVerificationError) do
        upgrader(wrong_version, dir, installed: "3.39.9").upgrade!(candidate)
      end
      assert_equal %w[trust upgrade untrust], wrong_version.commands.map(&:first)
    end
  end

  def test_receipt_failure_only_warns_after_a_successful_upgrade
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new
      failing_updater = ->(_candidate, _from_tap) { raise Safe::CaskReceipt::Mismatch, "receipt changed" }

      _stdout, stderr = capture_io do
        upgrader(runner, dir, receipt_updater: failing_updater).upgrade!(candidate)
      end

      assert_match(%r{Left the install receipt of ngrok pointing at 2h2d-co/safe-temp-[^:]+: receipt changed}, stderr)
      assert_equal %w[trust upgrade untrust], runner.commands.map(&:first)
      assert_empty Dir.glob(File.join(dir, "2h2d-co", "homebrew-safe-temp-*"))
    end
  end

  def test_default_receipt_update_refuses_unknown_or_temporary_source_taps
    cases = {
      "the cask has no source tap" => [nil, "abc123"],
      "the cask's tap 2h2d-co/safe-temp-1-ab is temporary" => [FakeTap.new("2h2d-co/safe-temp-1-ab", Pathname("/t")),
                                                             "abc123"],
      "the source commit of the installed cask file is unknown" => [FakeTap.new("homebrew/cask", Pathname("/t")),
                                                                    nil],
    }

    cases.each do |message, (tap, commit_sha)|
      Dir.mktmpdir do |dir|
        runner = FakeRunner.new
        runner.tap_directory = dir
        item_candidate = candidate
        item_candidate.item = Item.new("ngrok", tap)
        item_candidate.upgrade_commit_sha = commit_sha

        _stdout, stderr = capture_io do
          Safe::CaskUpgrader.new(
            runner: runner,
            brew_file: "/opt/homebrew/bin/brew",
            tap_directory: Pathname(dir),
            installed_versions: ->(_candidate) { ["3.39.10"] },
          ).upgrade!(item_candidate)
        end

        assert_match "Left the install receipt of ngrok pointing at 2h2d-co/safe-temp-", stderr
        assert_match message, stderr
      end
    end
  end

  def test_upgrade_writes_cask_to_temporary_tap_and_cleans_up
    Dir.mktmpdir do |dir|
      stale = Pathname(dir)/"2h2d-co/homebrew-safe-temp-stale"
      stale.mkpath
      (stale/Safe::CaskUpgrader::LOCK_FILENAME).write("")

      runner = FakeRunner.new
      upgrader(runner, dir).upgrade!(candidate)

      assert_equal NGROK_CASK, runner.observed_cask_content
      assert_equal %w[trust upgrade retarget-receipt untrust], runner.commands.map(&:first)
      env, brew_file, *upgrade_args = runner.calls[1]
      assert_equal "/opt/homebrew/bin/brew", brew_file
      assert_equal %w[upgrade --cask], upgrade_args.first(2)
      # Homebrew rejects file paths as package arguments, so the tap-qualified name selects the file.
      assert_match %r{\A2h2d-co/safe-temp-[^/]+/ngrok\z}, upgrade_args.last
      assert_equal "1", env.fetch("HOMEBREW_NO_AUTO_UPDATE")
      assert_equal "1", env.fetch("HOMEBREW_NO_ASK")
      refute env.key?("HOMEBREW_NO_REQUIRE_TAP_TRUST")
      assert_empty Dir.glob(File.join(dir, "2h2d-co", "homebrew-safe-temp-*"))
    end
  end

  def test_upgrade_trusts_only_the_temporary_tap_while_upgrading
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new
      upgrader(runner, dir).upgrade!(candidate)

      trust, upgrade, _receipt, untrust = runner.commands
      tap_name = upgrade.last.delete_suffix("/ngrok")
      assert_match %r{\A2h2d-co/safe-temp-[^/]+\z}, tap_name
      assert_equal ["trust", "--tap", tap_name], trust
      assert_equal "upgrade", upgrade.first
      assert_equal ["untrust", "--tap", tap_name], untrust
    end
  end

  def test_failed_upgrade_still_untrusts_and_removes_the_temporary_tap
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new(fail_on: "upgrade")

      error = assert_raises(RuntimeError) { upgrader(runner, dir).upgrade!(candidate) }

      assert_equal "upgrade failed", error.message
      assert_equal %w[trust upgrade untrust], runner.commands.map(&:first)
      assert_empty Dir.glob(File.join(dir, "2h2d-co", "homebrew-safe-temp-*"))
    end
  end

  def test_untrust_failure_does_not_hide_the_upgrade_failure
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new(fail_on: "upgrade")
      runner.define_singleton_method(:run!) do |executable, args:, env:, print_stdout:, print_stderr:|
        @calls << [env, executable, *args]
        raise "#{args.first} failed" if %w[upgrade untrust].include?(args.first)
      end

      error = nil
      _stdout, stderr = capture_io do
        error = assert_raises(RuntimeError) { upgrader(runner, dir).upgrade!(candidate) }
      end

      assert_equal "upgrade failed", error.message
      assert_match "Could not untrust temporary tap 2h2d-co/safe-temp-", stderr
    end
  end

  def test_untrust_failure_fails_an_otherwise_successful_upgrade
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new(fail_on: "untrust")

      error = assert_raises(RuntimeError) { upgrader(runner, dir).upgrade!(candidate) }

      assert_equal "untrust failed", error.message
      assert_empty Dir.glob(File.join(dir, "2h2d-co", "homebrew-safe-temp-*"))
    end
  end

  def test_failed_trust_skips_the_upgrade_and_the_untrust
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new(fail_on: "trust")

      assert_raises(RuntimeError) { upgrader(runner, dir).upgrade!(candidate) }

      assert_equal [%w[trust]], runner.commands.map { |args| args.first(1) }
      assert_empty Dir.glob(File.join(dir, "2h2d-co", "homebrew-safe-temp-*"))
    end
  end

  def test_upgrade_removes_no_autobump_from_the_temporary_tap_copy
    content = <<~RUBY
      cask "font-symbols-only-nerd-font" do
        version "3.5.1"
        sha256 "01172f37db8543edb102e5cb5c64101c9f4686630804d49b419aa07b23a69996"

        url "https://github.com/ryanoasis/nerd-fonts/releases/download/v\#{version}/NerdFontsSymbolsOnly.tar.xz"

        no_autobump! because: :bumped_by_upstream

        font "SymbolsNerdFont-Regular.ttf"
      end
    RUBY

    Dir.mktmpdir do |dir|
      runner = FakeRunner.new
      upgrader(runner, dir).upgrade!(candidate(content: content))

      assert_equal content.sub("  no_autobump! because: :bumped_by_upstream\n", ""), runner.observed_cask_content
    end
  end

  def test_remove_official_tap_only_calls_handles_multiline_calls_and_keeps_other_code
    content = <<~RUBY
      cask "example" do
        version "1.0" # café
        no_autobump!(
          because: "upstream publishes releases"
        )
        on_arm do
          no_autobump! because: :bumped_by_upstream
          url "https://example.com/arm.zip"
        end
        app "Example.app"
      end
    RUBY

    expected = <<~RUBY
      cask "example" do
        version "1.0" # café
        on_arm do
          url "https://example.com/arm.zip"
        end
        app "Example.app"
      end
    RUBY

    assert_equal expected, Safe::CaskUpgrader.remove_official_tap_only_calls(content)
  end

  def test_remove_official_tap_only_calls_keeps_content_without_them
    assert_equal NGROK_CASK, Safe::CaskUpgrader.remove_official_tap_only_calls(NGROK_CASK)
  end

  def test_unparseable_cask_source_is_rejected_before_any_brew_command
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new

      error = assert_raises(Safe::CaskDependencies::UnsupportedDependencyError) do
        upgrader(runner, dir).upgrade!(candidate(content: "cask \"ngrok\" do\n"))
      end
      assert_match "ngrok: cannot parse cask source", error.message

      error = assert_raises(Safe::CaskUpgrader::UnsupportedCaskSourceError) do
        upgrader(runner, dir, dependency_checker: ->(_candidate) { [] }).upgrade!(candidate(content: "cask \"ngrok\" do\n"))
      end
      assert_match "ngrok: cannot parse cask source", error.message

      assert_empty runner.calls
      assert_empty Dir.glob(File.join(dir, "2h2d-co", "homebrew-safe-temp-*"))
    end
  end

  def test_install_installs_the_temporary_tap_file_by_name_and_retargets_the_receipt
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new
      upgrader(runner, dir).install!(candidate(installed: nil))

      trust, install, receipt, untrust = runner.commands
      tap_name = trust.last
      assert_equal ["install", "--cask", "#{tap_name}/ngrok"], install
      assert_equal ["retarget-receipt", "ngrok", tap_name], receipt
      assert_equal ["untrust", "--tap", tap_name], untrust
      assert_equal NGROK_CASK, runner.observed_cask_content
      assert_empty Dir.glob(File.join(dir, "2h2d-co", "homebrew-safe-temp-*"))
    end
  end

  def test_install_records_a_cask_the_plan_added_as_a_dependency
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new
      dependency = candidate(installed: nil)
      dependency.required_by = ["distroav"]

      upgrader(runner, dir).install!(dependency)

      install = runner.commands.find { |args| args.first == "install" }
      assert_equal %w[install --as-dependency --cask], install.first(3)
    end
  end

  def test_install_refuses_to_run_while_a_dependency_is_missing
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new

      error = assert_raises(Safe::InstallQueue::UnsatisfiedDependenciesError) do
        upgrader(runner, dir, dependency_checker: ->(_candidate) { ["argyll-cms"] }).install!(candidate(installed: nil))
      end

      assert_equal ["argyll-cms"], error.dependencies
      assert_match "cannot safely install ngrok at 3.39.10", error.message
      assert_empty runner.calls
      assert_empty Dir.glob(File.join(dir, "2h2d-co", "homebrew-safe-temp-*"))
    end
  end

  def test_default_dependency_check_reads_the_cask_file
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new
      content = <<~RUBY
        cask "ngrok" do
          helper = "libndi"
          depends_on cask: helper
        end
      RUBY

      error = assert_raises(Safe::CaskDependencies::UnsupportedDependencyError) do
        upgrader(runner, dir).install!(candidate(content: content, installed: nil))
      end

      assert_equal "ngrok: cannot read `depends_on cask:`; it is not a string or an array of strings", error.message
      assert_empty runner.calls
    end
  end

  def test_install_or_upgrade_all_installs_a_cask_dependency_before_its_dependent
    Dir.mktmpdir do |dir|
      installed = []
      runner = FakeRunner.new do |command, args|
        installed << args.last.split("/").last if command == "install"
      end
      dependency_checker = lambda do |candidate|
        candidate.item.full_name == "distroav" && !installed.include?("libndi") ? ["libndi"] : []
      end
      distroav = cask_candidate("distroav", "6.1.1")
      libndi = cask_candidate("libndi", "6.2.0")
      libndi.required_by = ["distroav"]
      upgrader = upgrader(runner, dir, dependency_checker:)
      upgrader.instance_variable_set(:@installed_versions, ->(candidate) { [candidate.target_version] })

      result = upgrader.install_or_upgrade_all([distroav, libndi])

      assert_empty result.failures
      assert_equal %w[libndi distroav], installed
      assert_equal %w[libndi distroav], result.upgraded.map { |candidate| candidate.item.full_name }
    end
  end

  def test_install_or_upgrade_all_fails_a_cask_whose_dependency_failed
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new do |command, args|
        raise "download failed" if command == "install" && args.last.end_with?("/libndi")
      end
      dependency_checker = ->(candidate) { candidate.item.full_name == "distroav" ? ["libndi"] : [] }
      distroav = cask_candidate("distroav", "6.1.1")
      libndi = cask_candidate("libndi", "6.2.0")

      result = upgrader(runner, dir, dependency_checker:).install_or_upgrade_all([distroav, libndi])

      assert_empty result.upgraded
      assert_equal %w[libndi distroav], result.failures.map { |failure| failure.candidate.item.full_name }
      assert_instance_of Safe::InstallQueue::UnsatisfiedDependenciesError, result.failures.last.error
      assert_equal 1, runner.commands.count { |args| args.first == "install" }
    end
  end

  def test_verbose_upgrade_passes_verbose_to_homebrew
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new
      upgrader(runner, dir, verbose: true).upgrade!(candidate)

      upgrade = runner.commands.find { |args| args.first == "upgrade" }
      assert_equal ["upgrade", "--verbose", "--cask"], upgrade.first(3)
      assert_match %r{\A2h2d-co/safe-temp-[^/]+/ngrok\z}, upgrade.last
    end
  end

  def test_upgrade_fails_when_the_target_version_was_not_installed
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new

      error = assert_raises(Safe::CaskUpgrader::UpgradeVerificationError) do
        upgrader(runner, dir, installed: "3.39.9").upgrade!(candidate)
      end

      assert_match "expected 3.39.10", error.message
      assert_equal "untrust", runner.commands.last.first
      assert_empty Dir.glob(File.join(dir, "2h2d-co", "homebrew-safe-temp-*"))
    end
  end

  def test_cleanup_removes_only_stale_temp_taps
    Dir.mktmpdir do |dir|
      root = Pathname(dir)/"2h2d-co"
      root.mkpath

      stale_locked = root/"homebrew-safe-temp-stale-locked"
      active_locked = root/"homebrew-safe-temp-active-locked"
      incomplete = root/"homebrew-safe-temp-incomplete"
      unrelated = root/"homebrew-safe"

      paths = [stale_locked, active_locked, incomplete, unrelated]
      paths.each(&:mkpath)
      (stale_locked/Safe::CaskUpgrader::LOCK_FILENAME).write("")
      active_lock = File.open(active_locked/Safe::CaskUpgrader::LOCK_FILENAME, File::RDWR | File::CREAT, 0o600)
      active_lock.flock(File::LOCK_EX)

      runner = FakeRunner.new
      Safe::CaskUpgrader.cleanup_stale_temp_taps!(runner: runner, brew_file: "/opt/homebrew/bin/brew",
                                                  tap_directory: Pathname(dir), trusted_taps: -> { [] })

      refute_path_exists stale_locked
      assert_path_exists active_locked
      refute_path_exists incomplete
      assert_path_exists unrelated
      assert_empty runner.calls
    ensure
      active_lock&.close
    end
  end

  def test_cleanup_untrusts_temp_taps_whose_directory_is_gone_or_stale
    Dir.mktmpdir do |dir|
      root = Pathname(dir)/"2h2d-co"
      (root/"homebrew-safe-temp-crashed").mkpath
      (root/"homebrew-safe-temp-crashed"/Safe::CaskUpgrader::LOCK_FILENAME).write("")
      active = root/"homebrew-safe-temp-active"
      active.mkpath
      active_lock = File.open(active/Safe::CaskUpgrader::LOCK_FILENAME, File::RDWR | File::CREAT, 0o600)
      active_lock.flock(File::LOCK_EX)

      trusted = %w[
        2h2d-co/safe
        2h2d-co/safe-temp-active
        2h2d-co/safe-temp-crashed
        2h2d-co/safe-temp-deleted
        2h2d-co/tap
        someone/safe-temp-deleted
      ]
      runner = FakeRunner.new
      Safe::CaskUpgrader.cleanup_stale_temp_taps!(runner: runner, brew_file: "/opt/homebrew/bin/brew",
                                                  tap_directory: Pathname(dir), trusted_taps: -> { trusted })

      assert_equal [%w[untrust --tap 2h2d-co/safe-temp-crashed 2h2d-co/safe-temp-deleted]], runner.commands
      env, brew_file, = runner.calls.first
      assert_equal "/opt/homebrew/bin/brew", brew_file
      assert_equal "1", env.fetch("HOMEBREW_NO_AUTO_UPDATE")
      assert_path_exists active
    ensure
      active_lock&.close
    end
  end

  def test_cleanup_warns_instead_of_failing_when_untrust_fails
    Dir.mktmpdir do |dir|
      runner = FakeRunner.new(fail_on: "untrust")

      _stdout, stderr = capture_io do
        Safe::CaskUpgrader.cleanup_stale_temp_taps!(runner: runner, brew_file: "/opt/homebrew/bin/brew",
                                                    tap_directory: Pathname(dir),
                                                    trusted_taps: -> { ["2h2d-co/safe-temp-deleted"] })
      end

      assert_match "Could not untrust stale temporary taps 2h2d-co/safe-temp-deleted: untrust failed", stderr
    end
  end
end
