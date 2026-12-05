# frozen_string_literal: true

require "fileutils"
require "pathname"
require "prism"
require "securerandom"
require_relative "cask_dependencies"
require_relative "cask_receipt"
require_relative "install_queue"

module Safe
  class CaskUpgrader
    class UpgradeVerificationError < RuntimeError; end
    class UnsupportedCaskSourceError < RuntimeError; end

    # Homebrew allows these cask DSL calls only in official taps. They affect Homebrew's
    # own maintenance, not installation, so they are removed from the temporary tap copy.
    OFFICIAL_TAP_ONLY_CALLS = [:no_autobump!].freeze

    TEMP_TAP_USER = "2h2d-co"
    TEMP_TAP_PREFIX = "homebrew-safe-temp-"
    LOCK_FILENAME = ".brew-safe-temp-tap.lock"
    GLOBAL_LOCK_FILENAME = ".brew-safe-temp-taps.lock"
    # Homebrew names the tap at `Taps/<user>/homebrew-<repository>` as `<user>/<repository>`.
    TEMP_TAP_NAME_PATTERN = %r{\A#{TEMP_TAP_USER}/#{TEMP_TAP_PREFIX.delete_prefix("homebrew-")}[^/]+\z}

    BREW_ENV = {
      "HOMEBREW_NO_AUTO_UPDATE" => "1",
      "HOMEBREW_NO_ASK" => "1",
      "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK" => "1",
      "HOMEBREW_NO_ENV_HINTS" => "1",
    }.freeze

    # Removes the temporary taps and tap trust entries that an interrupted upgrade left behind.
    # A trust entry is stale when its tap directory is gone; active upgrades hold their tap's lock.
    def self.cleanup_stale_temp_taps!(runner:, brew_file:, tap_directory: nil, trusted_taps: method(:trusted_taps))
      with_global_lock(tap_directory) do |tap_root|
        remove_stale_temp_tap_directories(tap_root)

        stale_names = trusted_taps.call.select do |name|
          name.match?(TEMP_TAP_NAME_PATTERN) && !(tap_root/"homebrew-#{name.split("/").last}").directory?
        end
        next if stale_names.empty?

        begin
          runner.run!(brew_file, args: ["untrust", "--tap", *stale_names], env: BREW_ENV,
                                 print_stdout: false, print_stderr: true)
        rescue StandardError => e
          warn "Could not untrust stale temporary taps #{stale_names.join(", ")}: #{e.message}"
        end
      end
    end

    def self.trusted_taps
      require "trust"
      Homebrew::Trust.trusted_entries(:tap)
    end
    private_class_method :trusted_taps

    def self.remove_stale_temp_tap_directories(tap_root)
      tap_root.children.each do |path|
        next unless path.directory?
        next unless path.basename.to_s.start_with?(TEMP_TAP_PREFIX)

        FileUtils.rm_rf(path) if stale_temp_tap?(path)
      end
    end
    private_class_method :remove_stale_temp_tap_directories

    def self.with_global_lock(tap_directory)
      tap_root = Pathname(tap_directory || HOMEBREW_TAP_DIRECTORY)/TEMP_TAP_USER
      FileUtils.mkdir_p(tap_root)

      File.open(tap_root/GLOBAL_LOCK_FILENAME, File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        yield tap_root
      end
    end
    private_class_method :with_global_lock

    def self.stale_temp_tap?(path)
      lock = path/LOCK_FILENAME
      return true unless lock.file?

      lock_available?(lock)
    end
    private_class_method :stale_temp_tap?

    def self.lock_available?(lock)
      File.open(lock, File::RDWR) do |file|
        return false unless file.flock(File::LOCK_EX | File::LOCK_NB)

        file.flock(File::LOCK_UN)
        true
      end
    rescue Errno::ENOENT
      true
    end
    private_class_method :lock_available?

    # dependency_checker: ->(candidate) { names of the formulae and casks Homebrew would install with it }.
    def initialize(runner:, brew_file:, tap_directory: nil, installed_versions: nil, receipt_updater: nil,
                   dependency_checker: nil, verbose: false)
      @runner = runner
      @verbose = verbose
      @brew_file = brew_file
      @tap_directory = Pathname(tap_directory || HOMEBREW_TAP_DIRECTORY)
      @installed_versions = installed_versions || method(:default_installed_versions)
      @receipt_updater = receipt_updater || method(:default_receipt_update)
      @dependency_checker = dependency_checker || method(:default_unsatisfied_dependencies)
    end

    # Installs candidates without an installed version and upgrades the others.
    # A cask waits until the other candidates it depends on are in place.
    def install_or_upgrade_all(candidates)
      Safe::InstallQueue.run(candidates) do |candidate|
        candidate.installed_version ? upgrade!(candidate) : install!(candidate)
      end
    end

    def upgrade!(candidate)
      install_target!(candidate, operation: "upgrade")
    end

    def install!(candidate)
      install_target!(candidate, operation: "install")
    end

    # Writes the candidate's cask file to a temporary tap and trusts the tap for the
    # duration of the block. Yields the tap-qualified cask name and the tap name.
    # Homebrew accepts only package names as arguments, so the name, not the file
    # path, selects this file. The tap is untrusted and removed afterwards.
    def with_temporary_tap(candidate)
      if candidate.upgrade_source_content.to_s.empty?
        raise "missing cask source content for #{candidate.item.full_name}"
      end
      raise "missing cask source path for #{candidate.item.full_name}" if candidate.upgrade_source_path.to_s.empty?

      source_path = Pathname(candidate.upgrade_source_path.to_s)
      if source_path.absolute? || source_path.each_filename.include?("..")
        raise "unsafe cask source path for #{candidate.item.full_name}"
      end
      tap_content = temporary_tap_content(candidate)

      tap_lock = nil
      tap_path = nil
      self.class.send(:with_global_lock, @tap_directory) do |tap_root|
        self.class.send(:remove_stale_temp_tap_directories, tap_root)

        tap_path = tap_root/"#{TEMP_TAP_PREFIX}#{Process.pid}-#{SecureRandom.hex(8)}"
        FileUtils.mkdir_p(tap_path)
        tap_lock = File.open(tap_path/LOCK_FILENAME, File::RDWR | File::CREAT, 0o600)
        tap_lock.flock(File::LOCK_EX)
      end

      cask_path = tap_path/source_path
      FileUtils.mkdir_p(cask_path.dirname)
      cask_path.write(tap_content)

      tap_name = temp_tap_name(tap_path)
      tap_trusted = false
      block_error = nil
      begin
        run_brew("trust", "--tap", tap_name, print_stdout: @verbose)
        tap_trusted = true
        yield "#{tap_name}/#{cask_path.basename(".rb")}", tap_name
      rescue StandardError => e
        block_error = e
        raise
      ensure
        untrust_temp_tap(tap_name, block_error: block_error) if tap_trusted
      end
    ensure
      tap_lock&.close
      FileUtils.rm_rf(tap_path) if tap_path
    end

    def self.remove_official_tap_only_calls(content)
      result = Prism.parse(content)
      unless result.success?
        raise UnsupportedCaskSourceError, "cannot parse cask source: #{result.errors.map(&:message).join(", ")}"
      end

      # Prism reports byte offsets, so edit a binary copy.
      bytes = content.b
      ranges = official_tap_only_calls(result.value).map do |call|
        call_start = call.location.start_offset
        call_end = call.location.end_offset
        line_start = bytes.rindex("\n", call_start)&.succ || 0
        line_end = bytes.index("\n", call_end)&.succ || bytes.bytesize
        alone_on_its_lines = bytes[line_start...call_start].strip.empty? && bytes[call_end...line_end].strip.empty?
        alone_on_its_lines ? (line_start...line_end) : (call_start...call_end)
      end

      ranges.sort_by(&:begin).reverse_each { |range| bytes[range] = "" }
      stripped = bytes.force_encoding(content.encoding)

      reparsed = Prism.parse(stripped)
      raise UnsupportedCaskSourceError, "removing official-tap-only calls broke the cask source" unless reparsed.success?

      remaining = official_tap_only_calls(reparsed.value)
      unless remaining.empty?
        raise UnsupportedCaskSourceError, "could not remove #{remaining.map(&:name).uniq.join(", ")} from cask source"
      end

      stripped
    end

    def self.official_tap_only_calls(node)
      calls = []
      queue = [node]
      until queue.empty?
        current = queue.shift
        calls << current if current.is_a?(Prism::CallNode) && OFFICIAL_TAP_ONLY_CALLS.include?(current.name)
        queue.concat(current.compact_child_nodes)
      end
      calls
    end
    private_class_method :official_tap_only_calls

    private

    # Homebrew would install a missing dependency from current metadata, so the cask
    # waits until the plan has installed every dependency at a version that passed.
    def install_target!(candidate, operation:)
      dependencies = @dependency_checker.call(candidate).map(&:to_s).uniq
      if dependencies.any?
        raise Safe::InstallQueue::UnsatisfiedDependenciesError.new(candidate, dependencies, operation:)
      end

      with_temporary_tap(candidate) do |cask_ref, tap_name|
        run_brew(operation, *verbose_args, *dependency_args(candidate, operation), "--cask", cask_ref,
                 print_stdout: true)
        verify_target_installed!(candidate, operation:)
        retarget_receipt(candidate, from_tap: tap_name)
      end
    end

    def default_unsatisfied_dependencies(candidate)
      Safe::CaskDependencies.unsatisfied(candidate.upgrade_source_content.to_s).map(&:name)
    rescue Safe::CaskDependencies::UnsupportedDependencyError => e
      raise Safe::CaskDependencies::UnsupportedDependencyError, "#{candidate.item.full_name}: #{e.message}"
    end

    # A cask the plan installs as a dependency is recorded as one, as formulae are.
    def dependency_args(candidate, operation)
      operation == "install" && candidate.required_by ? ["--as-dependency"] : []
    end

    def temporary_tap_content(candidate)
      self.class.remove_official_tap_only_calls(candidate.upgrade_source_content)
    rescue UnsupportedCaskSourceError => e
      raise UnsupportedCaskSourceError, "#{candidate.item.full_name}: #{e.message}"
    end

    def temp_tap_name(tap_path)
      "#{TEMP_TAP_USER}/#{tap_path.basename.to_s.delete_prefix("homebrew-")}"
    end

    # Keeps the trust store clean without hiding the install or upgrade error that is
    # already being raised.
    def untrust_temp_tap(tap_name, block_error:)
      run_brew("untrust", "--tap", tap_name, print_stdout: @verbose)
    rescue StandardError => e
      raise if block_error.nil?

      warn "Could not untrust temporary tap #{tap_name}: #{e.message}"
    end

    # The upgrade has already succeeded, so a receipt that cannot be retargeted only warns.
    def retarget_receipt(candidate, from_tap:)
      @receipt_updater.call(candidate, from_tap)
    rescue StandardError => e
      warn "Left the install receipt of #{candidate.item.full_name} pointing at #{from_tap}: #{e.message}"
    end

    def default_receipt_update(candidate, from_tap)
      cask = candidate.item
      tap = cask.tap
      raise CaskReceipt::Mismatch, "the cask has no source tap" if tap.nil?
      raise CaskReceipt::Mismatch, "the cask's tap #{tap.name} is temporary" if tap.name.match?(TEMP_TAP_NAME_PATTERN)
      if candidate.upgrade_commit_sha.to_s.empty?
        raise CaskReceipt::Mismatch, "the source commit of the installed cask file is unknown"
      end

      CaskReceipt.retarget!(
        tabfile: CaskReceipt.tabfile(cask),
        from_tap: from_tap,
        version: candidate.target_version || candidate.latest_version,
        to_tap: tap.name,
        path: tap.path/candidate.upgrade_source_path,
        tap_git_head: candidate.upgrade_commit_sha,
      )
    end

    def run_brew(*args, print_stdout:)
      @runner.run!(@brew_file, args: args, env: BREW_ENV, print_stdout: print_stdout, print_stderr: true)
    end

    def verify_target_installed!(candidate, operation:)
      target_version = (candidate.target_version || candidate.latest_version).to_s
      installed_versions = @installed_versions.call(candidate).compact.map(&:to_s)
      return if installed_versions.include?(target_version)

      installed = installed_versions.empty? ? "none" : installed_versions.join(", ")
      raise UpgradeVerificationError,
            "#{candidate.item.full_name}: expected #{target_version} after #{operation}, " \
            "but installed version is #{installed}"
    end

    def default_installed_versions(candidate)
      [candidate.item.installed_version]
    end

    # Passes `--verbose` so Homebrew prints its verification and post-install steps.
    def verbose_args
      @verbose ? ["--verbose"] : []
    end
  end
end
