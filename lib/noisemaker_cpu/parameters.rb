# frozen_string_literal: true

require_relative "transpiler/shared_enums"
require_relative "automation"

module NoisemakerCpu
  # The API, CLI and DSL all use the same value conversions. Metadata min/max
  # values describe UI sliders, so they are not treated as hard render limits.
  module Parameters
    def self.choices(spec)
      return spec["choices"].compact if spec["choices"].is_a?(Hash)

      enum = spec["type"] == "palette" ? "palette" : spec["enum"]
      Transpiler::SharedEnums::SHARED_ENUMS[enum] || {}
    end

    def self.normalize(effect, params, float32 = true, allow_non_finite: false)
      raise ArgumentError, "parameters must be a Hash" unless params.is_a?(Hash)

      id = "#{effect['namespace']}/#{effect['func']}"
      params.each_with_object({}) do |(name, value), result|
        name = name.to_s
        raise ArgumentError, "#{id}: duplicate parameter #{name.inspect}" if result.key?(name)
        spec = effect.fetch("params")[name]
        raise ArgumentError, "#{id}: unknown parameter #{name.inspect}" unless spec
        begin
          raise ArgumentError, "bind surfaces in the inputs Hash" if spec["type"] == "surface"
          result[name] = coerce(spec, value, float32, allow_non_finite: allow_non_finite)
        rescue ArgumentError, TypeError => error
          raise ArgumentError, "#{id} parameter #{name.inspect}: #{error.message}"
        end
      end
    end

    def self.number(value, float32: true)
      number = Float(value)
      unless float32
        raise ArgumentError, "expected a finite number" unless number.finite?
        return number
      end
      rounded = [number].pack("e").unpack1("e")
      raise ArgumentError, "expected a finite float32 number" unless rounded.finite?
      rounded
    end

    def self.coerce(spec, value, float32 = true, allow_non_finite: false)
      type = spec["type"]
      # The DSL validator passes a JSON-cloned null let-bound argument through
      # bool (upstream's `value !== 0` coercion) and enum validation. On every
      # other type the oracle validator rejects that null, so the value must
      # not fall back to the default here.
      return value if value.nil? && allow_non_finite && %w[bool boolean member palette].include?(type)
      value = spec["default"] if value.nil? && !allow_non_finite
      # An `osc(...)` automation value (numeric params only, matching the
      # upstream uniformSpecs contract) is kept as-is here and resolved to a
      # concrete number per render in Renderer (see Automation). Other types
      # keep rejecting it below.
      return value if Automation.automation_value?(value) && (type == "float" || type == "int")

      case type
      when "float"
        # A float parameter may declare inline choices (the `rotation` parameter
        # of the palette filters). Upstream's validator resolves a bare
        # identifier against them and its unparser writes the choice name, so
        # they resolve here as for `int`.
        if spec["choices"].is_a?(Hash) && (value.is_a?(String) || value.is_a?(Symbol))
          options = spec["choices"]
          key = value.to_s.split(".").last
          names = options.select { |_name, item| !item.nil? }.keys
          unless options.key?(key) && !options[key].nil?
            raise ArgumentError, "expected a number or one of: #{names.join(', ')}"
          end
          value = options[key]
        end
        # The oracle validator rejects a JSON-cloned null on float parameters
        # instead of substituting the default.
        raise ArgumentError, "expected a finite number" if value.nil? && allow_non_finite
        number(value.nil? ? 0 : value, float32: float32)
      when "int", "enum", "member", "palette"
        options = choices(spec)
        if value.is_a?(String) || value.is_a?(Symbol)
          key = value.to_s.split(".").last
          return options[key] if options.key?(key)
          value = Integer(value.to_s, 10)
        end
        # The DSL validator passes a non-finite Number argument through enum
        # validation (member/palette/enum only: the oracle's int case keeps
        # requiring an integer, and its null was already rejected above). The
        # direct API keeps integer-only validation when the option is unset.
        return value if allow_non_finite && type != "int" && value.is_a?(Float) && !value.finite?
        unless value.is_a?(Integer) || (value.is_a?(Float) && value.finite? && value == value.to_i)
          raise ArgumentError, "expected an integer or one of: #{options.keys.join(', ')}"
        end
        value = value.to_i
        # Size dropdowns are presets; renderers also support smaller test atlases.
        custom_size = type == "int" && %w[volumeSize stateSize].include?(spec["uniform"])
        raise ArgumentError, "expected a positive size" if custom_size && value <= 0
        if !custom_size && !options.empty? && !options.value?(value)
          raise ArgumentError, "expected one of: #{options.keys.join(', ')} (or its numeric value)"
        end
        value
      when "bool", "boolean"
        # The DSL validator passes a non-finite Number (or a JSON-cloned null)
        # bool argument through upstream's `value !== 0` coercion; the direct
        # API keeps boolean-only validation when the option is unset.
        return value != 0 ? 1 : 0 if allow_non_finite && (value.is_a?(Numeric) || value.nil?)
        return 1 if value == true || value == 1 || value.to_s.strip.match?(/\A(?:1|true|yes|on)\z/i)
        return 0 if value == false || value == 0 || value.to_s.strip.match?(/\A(?:0|false|no|off)\z/i)
        raise ArgumentError, "expected true/false, 1/0, yes/no or on/off"
      when "string"
        # The pinned authority requires a string, resolves a bare or dotted
        # choice key to its canonical choice value, and rejects any other value
        # on a parameter that declares choices.
        raise ArgumentError, "expected a string" unless value.is_a?(String)

        if spec["choices"].is_a?(Hash)
          options = spec["choices"].compact
          # A trailing dot splits to an empty key, which the authority rejects.
          key = value.include?(".") ? value.split(".", -1).last : value
          if options.key?(key)
            value = options[key]
          elsif !options.value?(value)
            raise ArgumentError, "expected one of: #{options.keys.join(', ')}"
          end
        end
        value
      when "color", "vec2", "vec3", "vec4", "mat3"
        if type == "color" && value.is_a?(String)
          hex = value.delete_prefix("#")
          unless hex.match?(/\A(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})\z/)
            raise ArgumentError, "expected an RGB(A) hex color or an array of components"
          end
          hex = hex.chars.map { |digit| digit * 2 }.join if hex.length <= 4
          value = hex.scan(/../).map { |pair| pair.to_i(16).fdiv(255) }
        elsif value.is_a?(String)
          value = value.split(",", -1)
        end
        lengths = type == "color" ? [3, 4] : [type == "mat3" ? 9 : type[-1].to_i]
        unless value.is_a?(Array) && lengths.include?(value.length)
          raise ArgumentError, "expected #{lengths.join(' or ')} numeric components"
        end
        value.map { |component| number(component, float32: float32) }
      else
        value
      end
    end
  end
end
