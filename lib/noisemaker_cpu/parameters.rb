# frozen_string_literal: true

require_relative "transpiler/shared_enums"
require_relative "automation"

module NoisemakerCpu
  # The API, CLI and DSL all use the same value conversions. Metadata min/max
  # values describe UI sliders, so they are not treated as hard render limits.
  module Parameters
    DISCRETE_INT_LIMIT = 1 << 24

    # Exact binary64 ECMAScript Math.round semantics: half rounds toward +Infinity
    # without x + 0.5 rounding error at 0.49999999999999994; discrete zero is
    # returned as canonical Ruby Integer 0.
    def self.js_round(value)
      return value if value.is_a?(Integer)

      f = Float(value)
      raise ArgumentError, "expected a finite number" unless f.finite?

      whole = f.floor
      (f - whole) >= 0.5 ? whole + 1 : whole
    end

    # Round a numeric value by js_round, refuse non-finite or |round(x)| >= 2^24,
    # and optionally clamp to [min, max] after rounding.
    def self.coerce_discrete_int(value, min: nil, max: nil, clamp: false)
      raise ArgumentError, "expected a finite integer" if value == true || value == false || value.nil?

      f = value.is_a?(Integer) ? value.to_f : Float(value)
      raise ArgumentError, "expected a finite integer" unless f.finite?

      rounded = value.is_a?(Integer) ? value : js_round(f)
      if rounded.abs >= DISCRETE_INT_LIMIT
        raise ArgumentError, "integer magnitude must be below 2^24 (#{DISCRETE_INT_LIMIT})"
      end

      if clamp
        rounded = [rounded, js_round(min)].max if min.is_a?(Numeric) && min.to_f.finite?
        rounded = [rounded, js_round(max)].min if max.is_a?(Numeric) && max.to_f.finite?
      end
      rounded
    end

    def self.choices(spec)
      return spec["choices"].compact if spec["choices"].is_a?(Hash)

      enum = spec["type"] == "palette" ? "palette" : spec["enum"]
      Transpiler::SharedEnums::SHARED_ENUMS[enum] || {}
    end

    def self.normalize(effect, params)
      raise ArgumentError, "parameters must be a Hash" unless params.is_a?(Hash)

      id = "#{effect['namespace']}/#{effect['func']}"
      aliases = effect["paramAliases"]
      string_keys = {}
      params.each do |raw_name, _val|
        key = raw_name.to_s
        raise ArgumentError, "#{id}: duplicate parameter #{key.inspect}" if string_keys.key?(key)

        string_keys[key] = true
      end

      params.each_with_object({}) do |(raw_name, value), result|
        supplied = raw_name.to_s
        name = (aliases.is_a?(Hash) && aliases.key?(supplied)) ? aliases[supplied] : supplied
        if supplied != name
          warn "param '#{supplied}' is deprecated, use '#{name}' instead. Aliases will be removed on 2028-06-01."
        end
        # Canonical name wins when both an alias and its canonical name are supplied.
        next if supplied != name && string_keys.key?(name)
        raise ArgumentError, "#{id}: duplicate parameter #{name.inspect}" if result.key?(name)

        spec = effect.fetch("params")[name]
        raise ArgumentError, "#{id}: unknown parameter #{supplied.inspect}" unless spec
        begin
          raise ArgumentError, "bind surfaces in the inputs Hash" if spec["type"] == "surface"
          raise ArgumentError, "expected a string" if spec["type"] == "string" && value.nil?
          result[name] = coerce(spec, value)
        rescue ArgumentError, TypeError => error
          raise ArgumentError, "#{id} parameter #{name.inspect}: #{error.message}"
        end
      end
    end

    def self.number(value)
      number = Float(value)
      rounded = [number].pack("e").unpack1("e")
      raise ArgumentError, "expected a finite float32 number" unless rounded.finite?
      rounded
    end

    def self.coerce(spec, value)
      value = spec["default"] if value.nil?
      type = spec["type"]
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
        number(value.nil? ? 0 : value)
      when "int", "enum", "member", "palette"
        options = choices(spec)
        if value.is_a?(String) || value.is_a?(Symbol)
          key = value.to_s.split(".").last
          return options[key] if options.key?(key)
          value = Integer(value.to_s, 10)
        end
        custom_size = type == "int" && %w[volumeSize stateSize].include?(spec["uniform"])
        if type == "int"
          value = coerce_discrete_int(
            value,
            min: custom_size ? nil : spec["min"],
            max: custom_size ? nil : spec["max"],
            clamp: !custom_size
          )
        else
          unless value.is_a?(Integer) || (value.is_a?(Float) && value.finite? && value == value.to_i)
            raise ArgumentError, "expected an integer or one of: #{options.keys.join(', ')}"
          end
          value = value.to_i
        end
        # Size dropdowns are presets; renderers also support smaller test atlases.
        raise ArgumentError, "expected a positive size" if custom_size && value <= 0
        if !custom_size && !options.empty? && !options.value?(value)
          raise ArgumentError, "expected one of: #{options.keys.join(', ')} (or its numeric value)"
        end
        value
      when "bool", "boolean"
        return 1 if value == true || value == 1 || value.to_s.strip.match?(/\A(?:1|true|yes|on)\z/i)
        return 0 if value == false || value == 0 || value.to_s.strip.match?(/\A(?:0|false|no|off)\z/i)
        raise ArgumentError, "expected true/false, 1/0, yes/no or on/off"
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
        value.map { |component| number(component) }
      when "string"
        raise ArgumentError, "expected a string" unless value.is_a?(String)
        if spec["choices"].is_a?(Hash)
          options = spec["choices"].compact
          key = value.include?(".") ? value.split(".", -1).last : value
          if options.key?(key)
            value = options[key]
          elsif !options.value?(value)
            raise ArgumentError, "expected one of: #{options.keys.join(', ')}"
          end
        end
        value
      else
        value
      end
    end
  end
end
