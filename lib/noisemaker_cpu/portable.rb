# frozen_string_literal: true

module NoisemakerCpu
  # Portable effect format admission and pass normalization.
  module Portable
    SUPPORTED_PORTABLE_FORMAT = "noisemaker-portable-effect"
    SUPPORTED_PORTABLE_VERSIONS = [2].freeze

    # Validate that a Portable effect definition declares a supported format
    # and integer version. Legacy non-portable definitions omitting `format`
    # pass through unchanged regardless of unrelated `version` metadata.
    def self.assert_supported_portable_definition(definition, effect_id = "<effect>")
      raise ArgumentError, "#{effect_id}: effect definition must be a Hash" unless definition.is_a?(Hash)

      return definition unless definition.key?("format")

      fmt = definition["format"]
      version = definition["version"]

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

    # Normalize either an array or a Portable v2 object-keyed passes Hash to an Array,
    # retaining each object key as the pass name when omitted.
    def self.normalize_passes(passes)
      return passes.dup if passes.is_a?(Array)
      if passes.is_a?(Hash)
        return passes.map do |pass_name, pass_def|
          if pass_def.is_a?(Hash) && !pass_def.key?("name")
            { "name" => pass_name.to_s }.merge(pass_def)
          else
            pass_def
          end
        end
      end

      []
    end
  end
end
