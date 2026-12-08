# frozen_string_literal: true

module NoisemakerCpu
  # Portable effect format admission and pass normalization.
  module Portable
    SUPPORTED_PORTABLE_FORMAT = "noisemaker-portable-effect"
    SUPPORTED_PORTABLE_VERSIONS = [2].freeze
    TILING_MODES = %w[exact overlap none].freeze
    LOOP_LEVELS = %w[noise exact].freeze
    RADIUS_PX_KEYS = %w[px renderScale].freeze
    RADIUS_PARAM_KEYS = %w[param scale add min max abs renderScale].freeze
    RADIUS_COMBINE_KEYS = %w[max sum prod].freeze

    def self.finite_number?(value)
      (value.is_a?(Integer) || value.is_a?(Float)) && value.finite?
    end
    private_class_method :finite_number?

    def self.validate_sampling_radius(spec, globals_map, base_path, depth, errors)
      if depth > 8
        errors << "#{base_path} exceeds maximum nesting depth"
        return
      end
      if finite_number?(spec)
        errors << "#{base_path} must be a non-negative finite number" if spec < 0
        return
      end
      unless spec.is_a?(Hash)
        errors << "#{base_path} must be a non-negative number or a radius expression object"
        return
      end
      if spec.empty?
        errors << "#{base_path} must not be empty"
        return
      end
      has_px = spec.key?("px")
      has_param = spec.key?("param")
      combine_key = nil
      if !has_px && !has_param
        combine_key = RADIUS_COMBINE_KEYS.find { |k| spec.key?(k) }
      end
      form_count = (has_px ? 1 : 0) + (has_param ? 1 : 0) + (combine_key ? 1 : 0)
      if form_count != 1
        errors << "#{base_path} must specify exactly one of px, param, max, sum, or prod"
        return
      end
      if has_px
        spec.each_key do |k|
          errors << "#{base_path}.#{k} is not a recognized pixel-radius field" unless RADIUS_PX_KEYS.include?(k)
        end
        px = spec["px"]
        errors << "#{base_path}.px must be a non-negative finite number" unless finite_number?(px) && px >= 0
        if spec.key?("renderScale") && !(spec["renderScale"] == true || spec["renderScale"] == false)
          errors << "#{base_path}.renderScale must be a boolean"
        end
        return
      end
      if has_param
        spec.each_key do |k|
          errors << "#{base_path}.#{k} is not a recognized parameter-radius field" unless RADIUS_PARAM_KEYS.include?(k)
        end
        param = spec["param"]
        if !param.is_a?(String) || param.empty?
          errors << "#{base_path}.param must be a non-empty parameter name"
        elsif globals_map.is_a?(Hash) && !globals_map.key?(param)
          errors << "#{base_path}.param names '#{param}', which is not declared in globals"
        end
        %w[scale add min max].each do |num_key|
          if spec.key?(num_key) && !finite_number?(spec[num_key])
            errors << "#{base_path}.#{num_key} must be a finite number"
          end
        end
        mn = spec["min"]
        mx = spec["max"]
        errors << "#{base_path}.min must be non-negative" if finite_number?(mn) && mn < 0
        errors << "#{base_path}.max must be non-negative" if finite_number?(mx) && mx < 0
        errors << "#{base_path}.min (#{mn}) must not exceed max (#{mx})" if finite_number?(mn) && finite_number?(mx) && mn > mx
        %w[abs renderScale].each do |bool_key|
          if spec.key?(bool_key) && !(spec[bool_key] == true || spec[bool_key] == false)
            errors << "#{base_path}.#{bool_key} must be a boolean"
          end
        end
        return
      end
      spec.each_key do |k|
        errors << "#{base_path}.#{k} is not allowed alongside '#{combine_key}'" unless k == combine_key
      end
      items = spec[combine_key]
      if !items.is_a?(Array) || items.empty?
        errors << "#{base_path}.#{combine_key} must be a non-empty array of radius expressions"
        return
      end
      items.each_with_index do |item, i|
        validate_sampling_radius(item, globals_map, "#{base_path}.#{combine_key}.#{i}", depth + 1, errors)
      end
    end
    private_class_method :validate_sampling_radius

    def self.validate_tiling_and_loop(definition, effect_id)
      errors = []
      tiling = definition["tiling"]
      reason = definition["tilingReason"]
      radius = definition["samplingRadius"]
      has_tiling = !tiling.nil?
      has_reason = !reason.nil?
      has_radius = !radius.nil?
      if !has_tiling
        errors << 'tilingReason requires tiling: "none"' if has_reason
        errors << "samplingRadius requires a tiling declaration" if has_radius
      elsif !tiling.is_a?(String) || !TILING_MODES.include?(tiling)
        errors << "invalid tiling #{tiling.inspect} (expected 'exact', 'overlap', or 'none')"
      elsif tiling == "exact"
        errors << 'tilingReason is only allowed when tiling is "none"' if has_reason
        if has_radius && !(finite_number?(radius) && radius == 0)
          errors << 'samplingRadius must be 0 or omitted when tiling is "exact"'
        end
      elsif tiling == "overlap"
        errors << 'tilingReason is only allowed when tiling is "none"' if has_reason
        if !has_radius
          errors << 'samplingRadius is required when tiling is "overlap"'
        else
          globals_map = definition["globals"].is_a?(Hash) ? definition["globals"] : definition["params"]
          validate_sampling_radius(radius, globals_map, "samplingRadius", 0, errors)
        end
      elsif tiling == "none"
        if !reason.is_a?(String) || reason.strip.empty?
          errors << 'tilingReason must be a non-empty string when tiling is "none"'
        end
        errors << 'samplingRadius must be omitted when tiling is "none"' if has_radius
      end
      loop_level = definition["loopLevel"]
      if !loop_level.nil? && (!loop_level.is_a?(String) || !LOOP_LEVELS.include?(loop_level))
        errors << "invalid loopLevel #{loop_level.inspect} (expected 'noise' or 'exact')"
      end
      raise ArgumentError, "#{effect_id}: #{errors.join('; ')}" unless errors.empty?
    end
    private_class_method :validate_tiling_and_loop

    # Validate that a Portable effect definition declares a supported format,
    # integer version, and authoritative tiling/loop metadata. Legacy non-portable
    # definitions omitting `format` pass through unchanged regardless of unrelated `version`.
    def self.assert_supported_portable_definition(definition, effect_id = "<effect>")
      raise ArgumentError, "#{effect_id}: effect definition must be a Hash" unless definition.is_a?(Hash)

      validate_tiling_and_loop(definition, effect_id)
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
