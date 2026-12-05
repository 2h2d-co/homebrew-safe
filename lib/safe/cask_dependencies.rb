# frozen_string_literal: true

require "prism"
require "rbconfig"
require_relative "dependency_plan"

module Safe
  # Reads the formulae and casks that a cask file declares with `depends_on` and finds
  # the ones Homebrew would install with the cask. Homebrew installs those from current
  # metadata, past the release-age gate, so the dependency plan gates them first.
  #
  # The file is parsed, not evaluated. Blocks for another architecture or for Linux are
  # skipped; blocks for macOS versions are read, so a dependency is never missed.
  module CaskDependencies
    class UnsupportedDependencyError < RuntimeError; end

    DEPENDENCY_TYPES = { "formula" => :formula, "cask" => :cask }.freeze
    FOREIGN_BLOCKS = { arm: %i[on_intel on_linux], intel: %i[on_arm on_linux] }.freeze

    module_function

    # Returns [[:formula or :cask, name]] in file order, without duplicates.
    def declared(content, arm: host_arm?)
      result = Prism.parse(content)
      unless result.success?
        raise UnsupportedDependencyError, "cannot parse cask source: #{result.errors.map(&:message).join(", ")}"
      end

      foreign = FOREIGN_BLOCKS.fetch(arm ? :arm : :intel)
      dependencies = []
      stack = [result.value]
      until stack.empty?
        node = stack.pop
        if node.is_a?(Prism::CallNode) && node.receiver.nil?
          next if node.block && foreign.include?(node.name)

          dependencies.concat(depends_on(node)) if node.name == :depends_on
        end
        stack.concat(node.compact_child_nodes.reverse)
      end
      dependencies.uniq
    end

    # Returns a DependencyPlan::Requirement for each declared dependency that is not
    # installed. Homebrew accepts any installed version, so the requirements do too.
    # formula_state and cask_state: ->(name) { { full_name:, installed_version:, satisfied: } }.
    def unsatisfied(content, arm: host_arm?, formula_state: method(:formula_state), cask_state: method(:cask_state))
      declared(content, arm:).filter_map do |type, name|
        state = (type == :formula ? formula_state : cask_state).call(name)
        next if state.fetch(:satisfied)

        Safe::DependencyPlan::Requirement.new(
          type: type,
          name: state.fetch(:full_name),
          installed_version: state[:installed_version],
          any_version: true,
        )
      end
    end

    def depends_on(call)
      arguments = call.arguments&.arguments || []
      arguments.flat_map do |argument|
        next [] unless argument.is_a?(Prism::KeywordHashNode) || argument.is_a?(Prism::HashNode)

        argument.elements.flat_map do |element|
          next [] unless element.is_a?(Prism::AssocNode) && element.key.is_a?(Prism::SymbolNode)

          type = DEPENDENCY_TYPES[element.key.unescaped]
          next [] unless type

          names(element.value, type).map { |name| [type, name] }
        end
      end
    end

    def names(node, type)
      nodes = node.is_a?(Prism::ArrayNode) ? node.elements : [node]
      nodes.map do |name_node|
        unless name_node.is_a?(Prism::StringNode)
          raise UnsupportedDependencyError, "cannot read `depends_on #{type}:`; it is not a string or an array of strings"
        end

        name_node.unescaped
      end
    end

    # Homebrew installs a formula dependency unless some version of it is installed and
    # linked into `opt`.
    def formula_state(name)
      require "formulary"

      formula = Formulary.factory(name)
      {
        full_name: formula.full_name,
        installed_version: formula.any_installed_version&.to_s,
        satisfied: formula.any_version_installed? && formula.optlinked?,
      }
    end

    def cask_state(name)
      require "cask/cask_loader"

      cask = Cask::CaskLoader.load(name)
      { full_name: cask.full_name, installed_version: cask.installed_version, satisfied: cask.installed? }
    end

    def host_arm?
      RbConfig::CONFIG.fetch("host_cpu", "").match?(/arm|aarch64/i)
    end
  end
end
