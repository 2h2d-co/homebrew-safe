# frozen_string_literal: true

require "set"

module Safe
  # Installs or upgrades candidates so that each one waits for the other candidates it
  # depends on. Formula and cask installers share it.
  module InstallQueue
    Failure = Struct.new(:candidate, :error, keyword_init: true)
    Result = Struct.new(:upgraded, :failures, keyword_init: true)

    class UnsatisfiedDependenciesError < RuntimeError
      attr_reader :dependencies

      def initialize(candidate, dependencies, operation:)
        @dependencies = dependencies
        target_version = candidate.target_version || candidate.latest_version
        super "cannot safely #{operation} #{candidate.item.full_name} at #{target_version}: " \
              "required dependencies are not satisfied: #{dependencies.join(", ")}"
      end
    end

    module_function

    # Yields each candidate to install or upgrade it. When the block raises
    # UnsatisfiedDependenciesError for dependencies that are all still pending, the
    # candidate is retried after them. Every other error fails the candidate.
    def run(candidates)
      pending = candidates.dup
      upgraded = []
      failures = []

      until pending.empty?
        pending_names = candidate_names(pending)
        deferred = []
        made_progress = false

        pending.each do |candidate|
          begin
            yield candidate
            upgraded << candidate
            made_progress = true
          rescue UnsatisfiedDependenciesError => e
            failure = Failure.new(candidate: candidate, error: e)
            if e.dependencies.all? { |dependency| pending_names.include?(dependency) }
              deferred << failure
            else
              failures << failure
              made_progress = true
            end
          rescue StandardError => e
            failures << Failure.new(candidate: candidate, error: e)
            made_progress = true
          end
        end

        break if deferred.empty?

        unless made_progress
          failures.concat(deferred)
          break
        end

        pending = deferred.map(&:candidate)
      end

      Result.new(upgraded: upgraded, failures: failures)
    end

    # A formula is known by its full and short name, a cask by its full name and token.
    def candidate_names(candidates)
      candidates.each_with_object(Set.new) do |candidate, names|
        item = candidate.item
        names << item.full_name.to_s
        names << item.name.to_s if candidate.type == :formula && item.respond_to?(:name)
        names << item.token.to_s if candidate.type == :cask && item.respond_to?(:token)
      end
    end
  end
end
