# frozen_string_literal: true

module NoisemakerCpu
  # Portable effect format admission and pass normalization.
  module Portable
    SUPPORTED_PORTABLE_FORMAT = "noisemaker-portable-effect"
    SUPPORTED_PORTABLE_VERSIONS = [1, 2].freeze

    # Validate that a Portable effect definition declares a supported format
    # and integer version. Legacy definitions without either field pass through.
    def self.assert_supported_portable_definition(definition, effect_id = "<effect>")
      raise ArgumentError, "#{effect_id}: effect definition must be a Hash" unless definition.is_a?(Hash)

      fmt = definition["format"]
      version = definition["version"]
      return definition if fmt.nil? && version.nil?

      unless fmt == SUPPORTED_PORTABLE_FORMAT
        raise ArgumentError, "#{effect_id}: unsupported portable format #{fmt.inspect}"
      end
      unless version.is_a?(Integer) && SUPPORTED_PORTABLE_VERSIONS.include?(version)
        supported = SUPPORTED_PORTABLE_VERSIONS.join(", ")
        raise ArgumentError,
              "#{effect_id}: unsupported portable format version #{version.inspect} (supported: #{supported})"
      end

      definition
    end

    # Normalize either an array or a Portable v2 object-keyed passes Hash to an Array.
    def self.normalize_passes(passes)
      return passes.dup if passes.is_a?(Array)
      return passes.values if passes.is_a?(Hash)

      []
    end
  end
end
