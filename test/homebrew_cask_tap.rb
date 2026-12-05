# frozen_string_literal: true

# Run through `brew ruby`; never installs packages.
# Loads a synthetic cask from a temporary tap by the name the cask installer passes,
# through `brew install --dry-run`. A Homebrew change to how it loads cask arguments
# fails here instead of in a user's upgrade.
require "system_command"
require_relative "../lib/safe/cask_upgrader"

Candidate = Struct.new(:item, :upgrade_source_path, :upgrade_source_content, keyword_init: true)
Item = Struct.new(:full_name)

CONTENT = <<~RUBY
  cask "brew-safe-probe" do
    version "1.0"
    sha256 :no_check

    url "https://example.com/brew-safe-probe-\#{version}.zip"
    name "brew-safe probe"
    desc "Synthetic cask for brew-safe checks"
    homepage "https://example.com/"

    no_autobump! because: :bumped_by_upstream

    app "Probe.app"
  end
RUBY

candidate = Candidate.new(
  item: Item.new("brew-safe-probe"),
  upgrade_source_path: "Casks/b/brew-safe-probe.rb",
  upgrade_source_content: CONTENT,
)
upgrader = Safe::CaskUpgrader.new(runner: SystemCommand, brew_file: HOMEBREW_BREW_FILE)

cask_ref = nil
tap_name = nil
outputs = {}
upgrader.with_temporary_tap(candidate) do |ref, name|
  cask_ref = ref
  tap_name = name
  # The installer adds --as-dependency for casks the dependency plan installs.
  [[], ["--as-dependency"]].each do |extra_args|
    result = SystemCommand.run!(
      HOMEBREW_BREW_FILE,
      args: ["install", *extra_args, "--cask", "--dry-run", ref],
      env: Safe::CaskUpgrader::BREW_ENV,
      print_stdout: false,
      print_stderr: false,
    )
    outputs[extra_args] = result.stdout + result.stderr
  end
end

raise "Unexpected cask name #{cask_ref}" unless cask_ref == "#{tap_name}/brew-safe-probe"
outputs.each do |extra_args, output|
  next if output.include?("Would install 1 cask") && output.include?(cask_ref)

  raise "Homebrew did not load #{cask_ref} from the temporary tap with #{extra_args.inspect}:\n#{output}"
end
raise "Left #{tap_name} trusted" if Safe::CaskUpgrader.send(:trusted_taps).include?(tap_name)

tap_directory = HOMEBREW_TAP_DIRECTORY/Safe::CaskUpgrader::TEMP_TAP_USER/"homebrew-#{tap_name.split("/").last}"
raise "Left #{tap_directory}" if tap_directory.exist?

puts "Homebrew cask tap checks passed"
