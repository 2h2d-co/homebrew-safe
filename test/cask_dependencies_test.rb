# frozen_string_literal: true

require "minitest/autorun"
require "safe/cask_dependencies"

class CaskDependenciesTest < Minitest::Test
  def test_reads_formula_and_cask_dependencies_in_file_order
    content = <<~RUBY
      cask "example" do
        version "1.0"

        depends_on cask: "libndi"
        depends_on formula: ["argyll-cms", "zstd"]
        depends_on macos: ">= :monterey", formula: "argyll-cms"

        app "Example.app"
      end
    RUBY

    assert_equal [[:cask, "libndi"], [:formula, "argyll-cms"], [:formula, "zstd"]],
                 Safe::CaskDependencies.declared(content, arm: true)
  end

  def test_skips_blocks_for_the_other_architecture_and_linux
    content = <<~RUBY
      cask "example" do
        on_arm do
          depends_on formula: "arm-only"
        end
        on_intel do
          depends_on formula: "intel-only"
        end
        on_linux do
          depends_on formula: "linux-only"
        end
        on_sonoma :or_newer do
          depends_on cask: "sonoma-helper"
        end
      end
    RUBY

    assert_equal [[:formula, "arm-only"], [:cask, "sonoma-helper"]],
                 Safe::CaskDependencies.declared(content, arm: true)
    assert_equal [[:formula, "intel-only"], [:cask, "sonoma-helper"]],
                 Safe::CaskDependencies.declared(content, arm: false)
  end

  def test_ignores_other_depends_on_keys_and_casks_without_dependencies
    content = <<~RUBY
      cask "example" do
        depends_on macos: ">= :big_sur"
        depends_on arch: :arm64
        app "Example.app"
      end
    RUBY

    assert_empty Safe::CaskDependencies.declared(content, arm: true)
  end

  def test_rejects_dependencies_it_cannot_read_instead_of_missing_them
    content = <<~RUBY
      cask "example" do
        helper = "libndi"
        depends_on cask: helper
      end
    RUBY

    error = assert_raises(Safe::CaskDependencies::UnsupportedDependencyError) do
      Safe::CaskDependencies.declared(content, arm: true)
    end
    assert_match "cannot read `depends_on cask:`", error.message
  end

  def test_rejects_unparseable_cask_files
    assert_raises(Safe::CaskDependencies::UnsupportedDependencyError) do
      Safe::CaskDependencies.declared("cask \"example\" do\n", arm: true)
    end
  end

  def test_unsatisfied_returns_any_version_requirements_for_missing_dependencies
    content = <<~RUBY
      cask "example" do
        depends_on formula: ["argyll-cms", "zstd", "python@3.14"]
        depends_on cask: ["libndi", "macfuse"]
      end
    RUBY
    formulae = {
      "argyll-cms" => { full_name: "argyll-cms", installed_version: nil, satisfied: false },
      "zstd" => { full_name: "zstd", installed_version: "1.5.7", satisfied: true },
      "python@3.14" => { full_name: "python@3.14", installed_version: "3.14.1", satisfied: false },
    }
    casks = {
      "libndi" => { full_name: "libndi", installed_version: nil, satisfied: false },
      "macfuse" => { full_name: "macfuse", installed_version: "5.1", satisfied: true },
    }

    requirements = Safe::CaskDependencies.unsatisfied(
      content,
      arm: true,
      formula_state: formulae.method(:fetch),
      cask_state: casks.method(:fetch),
    )

    assert_equal [
      [:formula, "argyll-cms", nil],
      [:formula, "python@3.14", "3.14.1"],
      [:cask, "libndi", nil],
    ], requirements.map { |requirement| [requirement.type, requirement.name, requirement.installed_version] }
    assert requirements.all?(&:any_version)
  end
end
