# frozen_string_literal: true

# Render a bundled effect: load metadata + transpiled kernel, run the pass(es).
#
# CPU renderer using the reference engine's canonical
# uniforms matching createCanonicalBindings, seed threading into an effect's
# own `seed` param, texture-filter model (only the declared externalTexture is
# 'linear'; pooled surfaces stay 'nearest'), per-pass quantization to the
# attachment's texture format, multi-pass named-attachment tracking, and
# pass-level uniform aliases.

require "json"

require_relative "kernel_cache"
require_relative "parameters"
require_relative "pass_runner"
require_relative "adapters"
require_relative "draw_ops"
require_relative "external_input"
require_relative "mesh_render"
require_relative "overlay_gen"
require_relative "automation"

require_relative "dsl"
require_relative "legacy_1x"
require_relative "runtime"
require_relative "surface"
require_relative "view_context"
require_relative "texture_format"
require_relative "palette_data"
require_relative "iteration"
require_relative "scatter_adapters"
require_relative "sink_manager"
require_relative "frame_export_queue"
require_relative "cpu_frame_export_adapter"

module NoisemakerCpu
  # Reactive (MIDI/audio) effects: their kernels read the external-input
  # uniforms bound by render_effect (renderer.js REACTIVE_EFFECT_IDS).
  REACTIVE_EFFECT_IDS = %w[synth/roll synth/scope synth/spectrum].freeze
  # Upstream mesh-texture convention (renderer.js MESH_TEX_WIDTH/HEIGHT).
  MESH_TEX_WIDTH = 256
  MESH_TEX_HEIGHT = 256

  module Renderer
    @cache = NoisemakerCpu::KernelCache.new

    def self.f32(x)
      [x].pack("e").unpack1("e")
    end

    def self._chain_bundle?(value)
      value.is_a?(Hash) && value.key?("image")
    end

    def self._chain_bundle(value)
      return value if _chain_bundle?(value)

      { "image" => value, "volume" => nil, "geometry" => nil, "volumeSize" => nil }
    end

    def self._input_bundle(inputs)
      {
        "image" => inputs["inputTex"],
        "volume" => inputs["inputTex3d"],
        "geometry" => inputs["inputGeo"],
        "volumeSize" => inputs["inputTex3d"]&.width,
      }
    end

    def self._inherit_volume_size(eff, params, bundle)
      volume = bundle["volume"]
      domain = eff["domain"] || "image"
      return params if volume.nil? || !(eff["params"] || {}).key?("volumeSize")
      return params unless %w[volume-generator volume-filter volume-renderer].include?(domain)

      size = volume.width
      unless volume.height == size**2
        raise "#{eff['namespace']}/#{eff['func']} input volume atlas expected #{size}x#{size**2}, " \
              "received #{volume.width}x#{volume.height}"
      end
      params.merge("volumeSize" => size)
    end

    def self._bundle_output(name, input, resources)
      return input if name.nil? || name == "inputTex" || name == "inputTex3d" || name == "inputGeo"

      resources[name]
    end

    def self.bundle_dir
      ENV["NOISEMAKER_BUNDLE"] || File.join(File.dirname(__FILE__), "bundle")
    end

    def self.meta
      if (edition = NoisemakerCpu::Legacy1x.current_edition)
        return edition["meta"]
      end
      return @meta if @meta

      path = File.join(bundle_dir, "metadata.json")
      text = begin
        File.read(path, encoding: "UTF-8")
      rescue SystemCallError => e
        raise "cannot read bundle metadata #{path}: #{e.message}"
      end
      @meta = JSON.parse(text)
    end

    def self._kernel_for(key)
      if (edition = NoisemakerCpu::Legacy1x.current_edition)
        kernels = edition["kernels"]
        return kernels[key] if kernels.is_a?(Hash) && kernels.key?(key)

        kernel_files = edition["kernel_files"]
        unless kernel_files.is_a?(Hash) && kernel_files.key?(key)
          raise "legacy 1.x edition #{edition["resolved_version"]} has no bundled kernel for #{key}"
        end

        path = kernel_files[key]
        return edition["kernel_cache"].get(key, lambda do
          begin
            File.read(path, encoding: "UTF-8")
          rescue SystemCallError => e
            raise "cannot read legacy 1.x kernel #{path}: #{e.message}"
          end
        end)
      end

      @cache.get(key, lambda do
        fname = key.gsub(%r{[/:]}, "__")
        path = File.join(bundle_dir, "kernels", "ruby", "#{fname}.rb")
        begin
          File.read(path, encoding: "UTF-8")
        rescue SystemCallError => e
          raise "cannot read kernel #{path}: #{e.message}"
        end
      end)
    end

    def self._coerce(spec, value)
      Parameters.coerce(spec, value)
    end

    # The consumer-range spec upstream's expander builds for automation scaling
    # (shaders/src/runtime/expander.js uniformSpecs): a float/int parameter without
    # choices scales the 0..1 automation output into its declared min..max (0..100
    # when undeclared); an int parameter with choices (a conditional selector) is
    # only rounded to the selected integer, scaled into its declared range when it
    # declares one. Everything else gets no spec, so an automation value resolves
    # unscaled.
    def self._automation_param_spec(spec)
      return nil unless spec.is_a?(Hash)

      type = spec["type"]
      if (type == "float" || type == "int") && !spec["choices"]
        return {
          "min" => spec["min"].nil? ? 0 : spec["min"],
          "max" => spec["max"].nil? ? 100 : spec["max"],
        }
      end
      if type == "int" && spec["choices"]
        result = { "type" => "int" }
        if spec["min"].is_a?(Numeric) && spec["min"].finite? &&
           spec["max"].is_a?(Numeric) && spec["max"].finite?
          result["min"] = spec["min"]
          result["max"] = spec["max"]
        end
        return result
      end
      nil
    end

    # Resolves an `osc(...)` automation value to a concrete number for this
    # render, using the render's normalized time (the same normalized time the
    # canonical kernels receive). Non-automation values coerce as before. The
    # resolved float takes the same Parameters.number f32 rounding an
    # explicitly written numeric parameter takes, so an osc() parameter and
    # its resolved numeric value are interchangeable in the kernel input; a
    # rounded int selector stays an exact Integer (upstream rounds, and the
    # selector contract bypasses the choices re-validation a literal would
    # get, matching the reference engine).
    def self._coerce_param(spec, value, time)
      return _coerce(spec, value) unless Automation.automation_value?(value)

      resolved = Automation.resolve_automation_uniform(value, time, _automation_param_spec(spec))
      resolved.is_a?(Float) ? Parameters.number(resolved) : resolved
    end

    # Pack synth/remap's std140 data[267] block from the bound uniforms --
    # port of the reference remapUniformData. At zoneCount=0 this yields the
    # background color for every pixel.
    def self._remap_uniform_data(u, width, height)
      g = lambda { |name, default| u[name].nil? ? default : u[name] }
      data = Array.new(267) { [0.0, 0.0, 0.0, 0.0] }
      bg = g.call("bgColor", [0, 0, 0])
      data[0] = [bg[0], bg[1], bg[2], g.call("bgAlpha", 1)].map { |c| f32(c) }
      data[1] = [g.call("zoneCount", 0), g.call("smoothEdge", 0.04), 0, g.call("time", 0)].map { |c| f32(c) }
      (0..7).each do |zone|
        data[2 + zone] = [
          g.call("zone#{zone}_count", 0), g.call("zone#{zone}_active", 0),
          0, g.call("zone#{zone}_alpha", 1)
        ].map { |c| f32(c) }
        (0..31).each do |pair|
          v = g.call("zone#{zone}_v#{pair}", [0, 0, 0, 0])
          data[10 + (zone * 32) + pair] = v.map { |c| f32(c) }
        end
      end
      data[266] = [0.0 + width, 0.0 + height, 0, 0]
      data
    end

    # Match the reference engine's createCanonicalBindings.
    def self._canonical_uniforms(width, height, time, seed, effect_uniforms, frame: 0, delta_time: 0.0,
      full_width: width, full_height: height)
      res = [0.0 + width, 0.0 + height]
      full_res = [0.0 + full_width, 0.0 + full_height]
      # Upstream's Pipeline computes these scalar reciprocals on the CPU and
      # uploads them as uniforms instead of dividing in-shader (relaxed-math
      # backends lower a division to an approximate reciprocal multiply). The
      # transpiled kernels read them as plain bindings, so build them the same
      # way: tiling uses the full image's aspect and dimensions, otherwise the
      # render's own.
      aspect_value = full_res[0] / full_res[1]
      aspect = f32(aspect_value)
      u = {
        "renderScale" => f32(1.0),
        "speed" => 0,
        "seed" => f32(seed),
        "centerLoX" => 0,
        "centerLoY" => 0,
        "size" => [0.0, 0.0, 0.0, 0.0],
        "motion" => [0.0, 0.0, 0.0, 0.0]
      }
      u = u.merge(effect_uniforms) # effect params override base defaults
      u.merge(
        "resolution" => res, # canonical values always win
        "fullResolution" => full_res,
        "tileOffset" => [0.0, 0.0],
        "aspectRatio" => aspect,
        "aspect" => aspect,
        "aspectInv" => f32(1.0 / aspect_value),
        "invFullResolution" => [f32(1.0 / full_res[0]), f32(1.0 / full_res[1])],
        "time" => f32(time),
        "globalTime" => f32(time),
        "deltaTime" => f32(delta_time),
        "frame" => frame
      ).tap { |u| NoisemakerCpu::ViewContext.write_globals(u, full_res[0].to_i, full_res[1].to_i) }
    end

    def self._surface_input(spec, name, inputs)
      sampler = spec["uniform"] || spec["texture"] || name
      return inputs[sampler] if inputs.key?(sampler)
      return inputs[name] if inputs.key?(name)

      inputs["inputTex"] if spec["default"] == "inputTex"
    end

    def self._normalize_iteration_params(eff, params, inputs, seed, time: 0.0)
      params = Parameters.normalize(eff, params)
      normalized = {}
      effect_uniforms = {}
      surface_params = {}
      (eff["params"] || {}).each do |pname, spec|
        next unless spec.is_a?(Hash)

        if (spec["type"] || "") == "surface"
          sampler = spec["uniform"] || spec["texture"] || pname
          surface = _surface_input(spec, pname, inputs)
          surface_params[sampler] = surface
          normalized[pname] = surface
          effect_uniforms[spec["colorModeUniform"]] = surface.nil? ? 0 : 1 if spec["colorModeUniform"]
          next
        end

        value = if pname == "seed" && !params.key?("seed")
                  _coerce(spec, seed)
                else
                  _coerce_param(spec, params[pname], time)
                end
        normalized[pname] = value
        effect_uniforms[spec["uniform"]] = value unless spec["uniform"].nil?
        effect_uniforms[spec["define"]] = value unless spec["define"].nil?
      end
      [normalized, effect_uniforms, surface_params]
    end

    def self._texture_dimension(spec, axis, params, width, height, resources = nil)
      fallback = axis == :width ? width : height
      return fallback if spec.nil? || spec == "input" || spec == "screen" || spec == "auto" || spec == "resolution" || spec == "100%"
      return [1, spec.round].max if spec.is_a?(Numeric)

      if spec.is_a?(String)
        percent = /\A(\d+(?:\.\d+)?)%\z/.match(spec)
        return [1, (fallback * percent[1].to_f / 100).round].max if percent

        raise "unsupported canonical texture dimension #{spec.inspect}"
      end
      if spec.is_a?(Hash)
        if spec["inputOverride"] && resources
          input = resources[spec["inputOverride"]]
          return axis == :width ? input.width : input.height if input.respond_to?(:data)
        end
        if spec.key?("param")
          has_transform = spec.key?("power") || spec.key?("multiply")
          param_default = spec["paramDefault"] || spec["default"] || 64
          value = params[spec["param"]]
          value = param_default if value.nil?
          value *= spec["multiply"] if spec.key?("multiply")
          value = value**spec["power"] if spec.key?("power")
          value = spec["default"] if has_transform && !params.key?(spec["param"]) && !spec["default"].nil?
          return [1, value.round].max
        end
        if spec.key?("screenDivide")
          divisor = params[spec["screenDivide"]]
          divisor = spec["default"] if divisor.nil?
          divisor = 1 if divisor.nil?
          divisor = [1, divisor].max
          return [1, fallback.fdiv(divisor).ceil].max
        end
        if spec.key?("scale")
          computed = (fallback * spec["scale"]).floor
          if spec["clamp"].is_a?(Hash)
            computed = [spec["clamp"]["min"], computed].max unless spec["clamp"]["min"].nil?
            computed = [computed, spec["clamp"]["max"]].min unless spec["clamp"]["max"].nil?
          end
          return [1, computed].max
        end
      end
      raise "unsupported canonical texture dimension #{spec.inspect}"
    end

    def self._destination(eff, output_name, params, width, height, pass: nil, resources: nil)
      spec = (eff["textures"] || {})[output_name] || {}
      viewport = pass && pass["viewport"] || {}
      width_spec = viewport.key?("w") && !viewport["w"].nil? ? viewport["w"] : (viewport["width"] || spec["width"])
      height_spec = viewport.key?("h") && !viewport["h"].nil? ? viewport["h"] : (viewport["height"] || spec["height"])
      output = NoisemakerCpu::Surface.new(
        _texture_dimension(width_spec, :width, params, width, height, resources),
        _texture_dimension(height_spec, :height, params, width, height, resources)
      )
      output.format = spec["format"] || "rgba16f"
      output
    end

    def self._pass_active?(pass, uniforms)
      conditions = pass["conditions"]
      return true if conditions.nil?

      (conditions["runIf"] || []).each do |entry|
        return false unless uniforms[entry["uniform"]].to_f == entry["equals"].to_f
      end
      (conditions["skipIf"] || []).each do |entry|
        return false if uniforms[entry["uniform"]].to_f == entry["equals"].to_f
      end
      true
    end

    def self._repeat_count(pass, uniforms)
      repeat = pass["repeat"]
      return [0, (uniforms[repeat] || 1).to_i].max if repeat.is_a?(String)

      repeat.nil? ? 1 : repeat.to_i
    end

    # Upstream (shaders/src/runtime/pipeline.js render()) executes each pass
    # exactly resolveRepeatCount(pass) times per frame — there is no group-level
    # multiplier. For iterated effects whose passes carry a `repeat`
    # (synth/navierStokes, synth/reactionDiffusion, synth3d/reactionDiffusion3d)
    # the pass repeat IS the per-frame iteration count, so the group loop must
    # not multiply it again; the documented iterationCount:0 bypass (zero
    # passes run) is still honored. All other iterated effects keep the
    # established `iterationCount` group loop (filter/temporalAberration
    # requires N=60).
    def self._iterated_count(definition, params)
      requested = params["iterationCount"]
      requested = [(requested || 1), 1].min if (definition["passes"] || []).any? { |pass| pass["repeat"] }
      requested.is_a?(Numeric) ? requested : 60
    end

    def self._pass_uniforms(pass, params, base_uniforms, effect_id = nil)
      uniforms = base_uniforms.dup
      (pass["uniforms"] || {}).each do |uniform_name, source|
        if source.is_a?(String) && params.key?(source)
          uniforms[uniform_name] = params[source]
        elsif source.is_a?(String) && base_uniforms.key?(source)
          uniforms[uniform_name] = base_uniforms[source]
        elsif !(source.is_a?(String) && source == uniform_name && uniforms.key?(uniform_name))
          uniforms[uniform_name] = source
        end
      end
      # Pass-level compile-time defines (pointsRender/pointsBillboardRender's
      # per-viewMode deposit variants). The reference bakes them in as
      # #defines; this port declares them as ordinary uniforms and binds the
      # literal value here, at the same precedence as a pass.uniforms literal.
      (pass["defines"] || {}).each { |name, value| uniforms[name] = value }
      _rotation_radians(effect_id, uniforms)
    end

    # The reference converts the `rotation` uniform from the definition's degrees
    # to radians for these three renderers before binding it
    # (src/runtime/renderer.js: withRotationRadians / RADIAN_ROTATION_RENDERERS).
    RADIAN_ROTATION_RENDERERS = [
      "render/renderLandscape3d",
      "render/pointsRender",
      "render/pointsBillboardRender"
    ].freeze

    def self._rotation_radians(effect_id, uniforms)
      return uniforms unless RADIAN_ROTATION_RENDERERS.include?(effect_id)

      degrees = uniforms["rotation"]
      case degrees
      when Numeric
        uniforms["rotation"] = (degrees.to_f * Math::PI) / 180.0
      when Array
        uniforms["rotation"] = degrees.map { |d| (d.to_f * Math::PI) / 180.0 }
      end
      uniforms
    end

    # A texture dimension spec reading the group's shared `stateSize` through
    # the `inherit: true` flag (upstream's inherited texture dimension): it
    # resolves against the scope's stateSize — `pointsEmit`'s value — and never
    # the behavior's own default over it. Every particle behavior's
    # `global_<behavior>_base_color` memory is sized this way, and several
    # behaviors (flock, hydraulic, lenia, physarum) declare no `stateSize`
    # global of their own.
    def self._declares_inherited_state_size_textures(eff)
      (eff["textures"] || {}).each_value do |texture|
        next unless texture.is_a?(Hash)

        %w[width height].each do |axis|
          spec = texture[axis]
          return true if spec.is_a?(Hash) && spec["inherit"] == true && spec["param"] == "stateSize"
        end
      end
      false
    end

    # The stateSize a step's normalized params observe: the group owner's value
    # whenever the step declares a `stateSize` param — or when its own textures
    # read the scope's stateSize through an `inherit: true` dimension (a joining
    # behavior's base-color memory) — and otherwise the shared particle fallback
    # size for an un-declared inherit-sized texture without an owner. Nil leaves
    # the step's own params untouched.
    def self._inherited_state_size(eff, owner_state_size)
      declares_state_size = (eff["params"] || {}).key?("stateSize")
      inherit_sized = _declares_inherited_state_size_textures(eff)
      if !owner_state_size.nil? && (declares_state_size || inherit_sized)
        owner_state_size
      elsif !declares_state_size && inherit_sized
        PARTICLE_STATE_FALLBACK_SIZE
      end
    end

    def self._initialize_iteration_state(eff, params, inputs, seed, width, height, owner_state_size: nil,
      time: 0.0)
      params = _inherit_volume_size(eff, params, _input_bundle(inputs))
      normalized, effect_uniforms, surface_params = _normalize_iteration_params(eff, params, inputs, seed,
                                                                                time: time)
      inherited_state_size = _inherited_state_size(eff, owner_state_size)
      unless inherited_state_size.nil?
        normalized["stateSize"] = inherited_state_size
        state_size_spec = eff["params"]["stateSize"]
        effect_uniforms[state_size_spec["uniform"]] = inherited_state_size unless state_size_spec.nil? || state_size_spec["uniform"].nil?
      end
      resources = {}
      inputs.each { |name, surface| resources[name] = surface unless surface.nil? }
      surface_params.each { |name, surface| resources[name] = surface unless surface.nil? }
      state = {
        "effect" => eff,
        "params" => normalized,
        "effect_uniforms" => effect_uniforms,
        "resources" => resources,
        "self_surface" => nil,
        # The un-normalized params the state was built from (automation values
        # still unresolved), kept so automation-driven params can re-resolve
        # against each iteration's own time (see _refresh_automation_params).
        "raw_params" => params,
        "inputs" => inputs,
        "owner_state_size" => owner_state_size,
      }
      reads_self = (eff["passes"] || []).any? do |pass|
        (pass["inputs"] || {}).values.any? { |name| name == "selfTex" || name == "feedback" }
      end
      if reads_self
        state["self_surface"] = _destination(eff, "outputTex", normalized, width, height)
        state["self_surface"].clear
        state["resources"]["selfTex"] = state["self_surface"]
        state["resources"]["feedback"] = state["self_surface"]
      end
      state
    end

    # Automation-driven params (`osc(...)`) re-resolve against each iteration's own
    # normalized time: the iteration loop rewinds time to emulate the upstream
    # frames the persistent-texture feedback accumulated, so an osc param must read
    # the same per-iteration time the kernels receive. Returns nil when the step
    # carries no automation, leaving the init-time params object authoritative.
    def self._refresh_automation_params(state, input_bundle, seed, time)
      raw = state["raw_params"]
      return nil if raw.nil? || !raw.any? { |_name, value| Automation.automation_value?(value) }

      eff = state["effect"]
      params = _inherit_volume_size(eff, raw, input_bundle)
      normalized, effect_uniforms, = _normalize_iteration_params(eff, params, state["inputs"], seed, time: time)
      owner = state["owner_state_size"]
      inherited_state_size = _inherited_state_size(eff, owner)
      unless inherited_state_size.nil?
        normalized["stateSize"] = inherited_state_size
        state_size_spec = eff["params"]["stateSize"]
        effect_uniforms[state_size_spec["uniform"]] = inherited_state_size unless state_size_spec.nil? || state_size_spec["uniform"].nil?
      end
      [normalized, effect_uniforms]
    end

    def self._seed_typed_resources(state, input_bundle, width, height)
      eff = state["effect"]
      resources = state["resources"]
      (eff["params"] || {}).each do |name, spec|
        next unless spec.is_a?(Hash) && %w[volume geometry].include?(spec["type"])

        input = spec["type"] == "volume" ? input_bundle["volume"] : input_bundle["geometry"]
        if input
          resources[name] = input
          next
        end
        next if resources.key?(name)

        output_name = spec["type"] == "volume" ? eff["outputTex3d"] : eff["outputGeo"]
        next unless output_name && (eff["textures"] || {}).key?(output_name)

        resources[name] = _destination(eff, output_name, state["params"], width, height).clear
      end
    end

    PARTICLE_STATE_FALLBACK_SIZE = 256

    PARTICLE_STATE_FALLBACK_FORMATS = {
      "global_xyz" => "rgba32f",
      "global_vel" => "rgba32f",
      "global_rgba" => "rgba8",
      "global_life_data" => "rgba16f",
    }.freeze

    def self._particle_destination(name, states, reference_state, width, height)
      declaring_state = states.find { |candidate| (candidate["effect"]["textures"] || {}).key?(name) }
      if declaring_state
        return _destination(
          declaring_state["effect"], name, declaring_state["params"], width, height
        )
      end

      size = reference_state["params"]["stateSize"] || 256
      surface = NoisemakerCpu::Surface.new(size, size)
      surface.format = PARTICLE_STATE_FALLBACK_FORMATS[name] || "rgba16f"
      surface
    end

    def self._shared_group_resource?(effect, name)
      legacy_1x = !NoisemakerCpu::Legacy1x.current_edition.nil?
      NoisemakerCpu::Iteration.shared_global_texture?(effect, name, legacy_1x: legacy_1x)
    end

    def self._iteration_destination(name, state, states, width, height, pass: nil)
      if _shared_group_resource?(state["effect"], name) && name != "global_accum"
        return _particle_destination(name, states, state, width, height)
      end

      _destination(
        state["effect"], name, state["params"], width, height,
        pass: pass, resources: state["resources"]
      )
    end

    def self._iteration_resource(name, state, states, group_resources, width, height)
      if _shared_group_resource?(state["effect"], name)
        return group_resources[name] if name == "global_accum"

        group_resources[name] ||= _particle_destination(name, states, state, width, height).clear
      else
        state["resources"][name]
      end
    end

    def self._ensure_iteration_resources(state, width, height)
      eff = state["effect"]
      (eff["textures"] || {}).each_key do |name|
        next if _shared_group_resource?(eff, name)
        next if state["resources"].key?(name)

        state["resources"][name] = _destination(eff, name, state["params"], width, height).clear
      end
    end

    def self._run_iteration_step(state, input, states:, group_resources:, width:, height:, seed:, time:, frame:,
      delta_time:)
      eff = state["effect"]
      resources = state["resources"]
      input_was_bundle = _chain_bundle?(input)
      input_bundle = _chain_bundle(input)
      resources["inputTex"] = input_bundle["image"] unless input_bundle["image"].nil?
      resources["inputTex3d"] = input_bundle["volume"] unless input_bundle["volume"].nil?
      resources["inputGeo"] = input_bundle["geometry"] unless input_bundle["geometry"].nil?
      refreshed = _refresh_automation_params(state, input_bundle, seed, time)
      if refreshed
        state["params"] = refreshed[0]
        state["effect_uniforms"] = refreshed[1]
      end
      _seed_typed_resources(state, input_bundle, width, height)
      _ensure_iteration_resources(state, width, height)
      base_uniforms = _canonical_uniforms(
        width, height, time, seed, state["effect_uniforms"], frame: frame, delta_time: delta_time
      )
      blank = NoisemakerCpu::Surface.new(1, 1)
      rt = NoisemakerCpu::Runtime.new
      last_output = nil

      (eff["passes"] || []).each do |pass|
        pass_uniforms = _pass_uniforms(pass, state["params"], base_uniforms, "#{eff['namespace']}/#{eff['func']}")
        next unless _pass_active?(pass, pass_uniforms)

        repeat = _repeat_count(pass, pass_uniforms)
        repeat.times do
          textures = {}
          (pass["inputs"] || {}).each do |uniform_name, resource_name|
            surface = _iteration_resource(resource_name, state, states, group_resources, width, height)
            surface = blank if surface.nil? && (resource_name == "selfTex" || resource_name == "feedback")
            surface ||= blank
            textures[uniform_name] = surface
          end
          output_names = (pass["outputs"] || {}).values
          raise "#{eff['func']} pass #{pass['name'].inspect} has no output" if output_names.empty?

          effect_id = "#{eff['namespace']}/#{eff['func']}"
          draw_op = pass["drawMode"] ? NoisemakerCpu::DrawOps.get_draw_op(effect_id, pass["program"]) : nil
          scatter = !pass["drawMode"].nil? && draw_op.nil?
          compiled = _kernel_for(pass["key"]) unless scatter || draw_op
          kernel = compiled && compiled[:kernel]
          adapter = compiled && NoisemakerCpu::Adapters.get_adapter(effect_id, pass["program"])
          kernel = adapter.call(rt, compiled) if adapter
          if !scatter && draw_op.nil? && (pass["drawBuffers"] || 0) >= 2 && compiled[:output_names]
            mapped_names = compiled[:output_names].map do |variable|
              destination_name = (pass["outputs"] || {})[variable]
              raise "#{eff['func']} pass #{pass['name'].inspect} has no destination for #{variable}" if destination_name.nil?

              destination_name
            end
            destinations = mapped_names.map { |name| _iteration_destination(name, state, states, width, height, pass: pass) }
            sizes = destinations.map { |surface| [surface.width, surface.height] }.uniq
            raise "#{eff['func']} pass #{pass['name'].inspect} MRT dimensions differ" unless sizes.length == 1

            # Upstream binds the canvas size as `resolution` to every pass; the pixel
            # loop still covers the state-sized MRT destinations.
            pass_uniforms = _pass_uniforms(
              pass,
              state["params"],
              _canonical_uniforms(
                width, height, time, seed, state["effect_uniforms"],
                frame: frame, delta_time: delta_time, full_width: width, full_height: height
              ),
              "#{eff['namespace']}/#{eff['func']}"
            )
            ctx = NoisemakerCpu::Ctx.new(
              rt: rt,
              uniforms: pass_uniforms,
              textures: textures,
              time: time,
              seed: seed,
              blank: blank
            )

            rendered = NoisemakerCpu::PassRunner.run_pass_mrt(
              kernel, ctx, destinations[0].width, destinations[0].height, destinations.length
            )
            rendered.each_with_index do |surface, index|
              surface.format = destinations[index].format
              NoisemakerCpu::TextureFormat.quantize_texture(surface, surface.format)
              if _shared_group_resource?(eff, mapped_names[index])
                group_resources[mapped_names[index]] = surface
              else
                resources[mapped_names[index]] = surface
              end
            end
            last_output = rendered[-1]
          else
            output_name = output_names[0]
            destination = _iteration_destination(output_name, state, states, width, height, pass: pass)
            pass_uniforms = _pass_uniforms(
              pass,
              state["params"],
              _canonical_uniforms(
                destination.width, destination.height, time, seed, state["effect_uniforms"],
                frame: frame, delta_time: delta_time, full_width: width, full_height: height
              ),
              "#{eff['namespace']}/#{eff['func']}"
            )
            ctx = NoisemakerCpu::Ctx.new(
              rt: rt,
              uniforms: pass_uniforms,
              textures: textures,
              resolution: [0.0 + destination.width, 0.0 + destination.height],
              time: time,
              seed: seed,
              blank: blank
            )
            if draw_op
              source_name = (pass["inputs"] || {}).keys.sort.first || "inputTex"
              source = textures[source_name] || textures["inputTex"] || blank
              previous = _iteration_resource(output_name, state, states, group_resources, width, height)
              destination.data.replace(previous.data) if previous && previous.data.length == destination.data.length
              result = destination
              draw_op.call(source, result, pass_uniforms)
            elsif scatter
              previous = _iteration_resource(output_name, state, states, group_resources, width, height)
              destination.data.replace(previous.data) if previous && previous.data.length == destination.data.length
              result = destination
              NoisemakerCpu::ScatterAdapters.run(pass["key"] || "#{eff['namespace']}/#{eff['func']}:#{pass['program']}",
                pass, pass_uniforms, textures, result)
            else
              result = if compiled[:uses_derivatives]
                       NoisemakerCpu::PassRunner.run_pass_deriv(
                           kernel, ctx, destination.width, destination.height
                         )
                       else
                         NoisemakerCpu::PassRunner.run_pass(
                           kernel, ctx, destination.width, destination.height
                         )
                       end
            end
            result.format = destination.format
            NoisemakerCpu::TextureFormat.quantize_texture(result, result.format)
            if _shared_group_resource?(eff, output_name)
              group_resources[output_name] = result
            else
              resources[output_name] = result
            end
            last_output = result
          end
        end
      end
      domain = eff["domain"] || "image"
      volume_domain = !%w[image loop-begin loop-end].include?(domain)
      image = if eff["outputTex"]
                _bundle_output(eff["outputTex"], input_bundle["image"], resources)
              else
                resources["outputTex"] || (volume_domain ? input_bundle["image"] : last_output)
              end
      volume = _bundle_output(eff["outputTex3d"], input_bundle["volume"], resources)
      geometry = _bundle_output(eff["outputGeo"], input_bundle["geometry"], resources)
      volume_size = if domain == "volume-generator"
                      state["params"]["volumeSize"] || volume&.width
                    else
                      input_bundle["volumeSize"] || state["params"]["volumeSize"] || volume&.width
                    end
      if volume_domain && volume.nil? && domain != "volume-renderer"
        raise "#{eff['namespace']}/#{eff['func']} did not produce outputTex3d"
      end
      if volume && %w[volume-generator volume-filter].include?(domain)
        expected_width = volume_size
        expected_height = volume_size**2
        unless volume.width == expected_width && volume.height == expected_height
          raise "#{eff['namespace']}/#{eff['func']} volume atlas expected #{expected_width}x#{expected_height}, " \
                "received #{volume.width}x#{volume.height}"
        end
      end
      result = if input_was_bundle || volume_domain
                 { "image" => image, "volume" => volume, "geometry" => geometry, "volumeSize" => volume_size }
               else
                 image
               end
      if image.nil? && !%w[volume-generator volume-filter].include?(domain)
        raise "#{eff['func']} did not produce outputTex"
      end

      if state["self_surface"]
        result_image = _chain_bundle(result)["image"]
        unless state["self_surface"].data.length == result_image.data.length
          raise "#{eff['func']} selfTex dimensions do not match output"
        end
        state["self_surface"].data.replace(result_image.data)
      end
      result
    end

    def self._render_iterated_effect(eff, params, inputs, width:, height:, seed:, time:)
      input_bundle = _input_bundle(inputs)
      typed = %w[volume-generator volume-filter volume-renderer].include?(eff["domain"]) ||
        !input_bundle["volume"].nil? || !input_bundle["geometry"].nil?
      params = _inherit_volume_size(eff, params, input_bundle)
      state = _initialize_iteration_state(eff, params, inputs, seed, width, height, time: time)
      states = [state]
      group_resources = {}
      count = _iterated_count(eff, state["params"])
      if count <= 0
        unless typed
          input = inputs["inputTex"]
          return input.clone unless input.nil?

          return NoisemakerCpu::Surface.new(width, height)
        end
        if typed && input_bundle.values_at("image", "volume", "geometry").any?
          return {
            "image" => input_bundle["image"]&.clone,
            "volume" => input_bundle["volume"]&.clone,
            "geometry" => input_bundle["geometry"]&.clone,
            "volumeSize" => input_bundle["volumeSize"],
          }
        end
        if (eff["domain"] || "image") == "volume-generator"
          output_name = eff["outputTex3d"]
          volume = _destination(eff, output_name, state["params"], width, height).clear
          geometry = if eff["outputGeo"] && eff["outputGeo"] != "inputGeo"
                       _destination(eff, eff["outputGeo"], state["params"], width, height).clear
                     end
          return { "image" => nil, "volume" => volume, "geometry" => geometry,
                   "volumeSize" => state["params"]["volumeSize"] || volume.width }
        end

        return NoisemakerCpu::Surface.new(width, height)
      end

      result = nil
      count.times do |index|
        iteration_time = NoisemakerCpu::Iteration.time_for(time, count, index)
        result = _run_iteration_step(
          state, typed ? input_bundle : inputs["inputTex"], states: states, group_resources: group_resources,
          width: width, height: height, seed: seed,
          time: iteration_time, frame: index, delta_time: NoisemakerCpu::Iteration::DELTA_TIME
        )
      end
      result
    end

    def self._render_typed_effect(eff, params, inputs, width:, height:, seed:, time:)
      input_bundle = _input_bundle(inputs)
      params = _inherit_volume_size(eff, params, input_bundle)
      state = _initialize_iteration_state(eff, params, inputs, seed, width, height, time: time)
      _run_iteration_step(
        state, input_bundle, states: [state], group_resources: {},
        width: width, height: height, seed: seed, time: time, frame: 0, delta_time: 0.0
      )
    end

    def self.render_effect(effect_id, params = nil, inputs = nil, width: 256, height: 256, seed: 1, time: 0.0,
      external_inputs: nil)
      params ||= {}
      inputs ||= {}
      external_inputs = (external_inputs || {}).transform_keys(&:to_s)
      eff = meta["effects"][effect_id]
      raise "unknown effect '#{effect_id}' (not in bundle)" if eff.nil?
      params = Parameters.normalize(eff, params)
      inputs = inputs.transform_keys(&:to_s)
      # A caller may pass a surface under its alias name (filter/lighting's
      # heightMap). Carry the value, including an explicit nil that unbinds
      # it, to the canonical sampler name the passes read.
      if (aliases = eff["paramAliases"]).is_a?(Hash)
        aliases.each do |old_key, new_key|
          next unless inputs.key?(old_key)

          inputs[new_key] = inputs[old_key] unless inputs.key?(new_key)
          inputs.delete(old_key)
        end
      end
      return _render_iterated_effect(eff, params, inputs, width: width, height: height, seed: seed, time: time) if eff["iterated"]
      if %w[volume-generator volume-filter volume-renderer].include?(eff["domain"])
        return _render_typed_effect(eff, params, inputs, width: width, height: height, seed: seed, time: time)
      end

      effect_uniforms = {}
      surface_params = {} # sampler-name -> provided Surface (or nil)
      eff["params"].keys.sort.each do |pname|
        spec = eff["params"][pname]
        next unless spec.is_a?(Hash)

        if (spec["type"] || "") == "surface"
          sampler = spec["uniform"] || spec["texture"] || pname
          surf = _surface_input(spec, pname, inputs)
          surface_params[sampler] = surf
          # colorModeUniform (e.g. mashup's layerN_active): 1 when the
          # surface is wired, 0 when unbound.
          effect_uniforms[spec["colorModeUniform"]] = surf.nil? ? 0 : 1 if spec["colorModeUniform"]
          next
        end
        val =
          if pname == "seed" && !params.key?("seed")
            # An effect's own `seed` param shares the GLSL uniform name with
            # the canonical render seed: thread the render seed into it so
            # `seed=` actually changes the generator's look (the big parity
            # unlock in the Python port).
            _coerce(spec, seed)
          else
            _coerce_param(spec, params[pname], time)
          end
        effect_uniforms[spec["uniform"]] = val unless spec["uniform"].nil?
        effect_uniforms[spec["define"]] = val unless spec["define"].nil?
      end

      # classicNoisedeck palette presets: a palette-type param > 0 selects
      # cosine-palette coefficients from the shared table.
      if (eff["namespace"] || "") == "classicNoisedeck"
        pal = eff["params"].keys.sort.find do |k|
          eff["params"][k].is_a?(Hash) && (eff["params"][k]["type"] || "") == "palette"
        end
        unless pal.nil?
          idx = _coerce(eff["params"][pal], params[pal])
          table = NoisemakerCpu::PaletteData::PALETTE_DATA
          idx_s = idx.to_s
          if idx_s =~ /\A\d+\z/ && idx_s.to_i.positive? && idx_s.to_i <= table.length
            e = table[idx_s.to_i - 1]
            effect_uniforms["paletteAmp"] = e[0..2]
            effect_uniforms["paletteFreq"] = e[4..6]
            effect_uniforms["paletteOffset"] = e[8..10]
            effect_uniforms["palettePhase"] = e[12..14]
            effect_uniforms["paletteMode"] = e[3] == 0 ? 3 : e[3].to_i
          end
        end
      end

      uniforms = _canonical_uniforms(width, height, time, seed, effect_uniforms)
      uniforms["data"] = _remap_uniform_data(uniforms, width, height) if effect_id == "synth/remap"
      blank = NoisemakerCpu::Surface.new(1, 1)

      # Reactive (MIDI/audio) uniform defaults and mesh/external data-texture
      # bindings. Mirrors the upstream pipeline's global-uniform stage
      # (renderer.js bindExternalInputs): the 128-float audio arrays and the
      # MIDI clock counter are bound only for the effects whose kernels
      # declare them, zero-initialized when no external state is supplied
      # (like WebGL uniform arrays), and the packed note grid uploads as a
      # 128x16 RGBA data texture. Mesh textures (`global_mesh0_*`) bind from
      # externalInputs.meshData -- the same packed RGBA arrays the upstream
      # uploadMeshData path feeds.
      pass_input_names = {}
      (eff["passes"] || []).each do |pp|
        (pp["inputs"] || {}).each_value { |v| pass_input_names[v] = 1 }
      end
      midi_state = external_inputs["midiState"]
      audio_state = external_inputs["audioState"]
      if REACTIVE_EFFECT_IDS.include?(effect_id)
        uniforms["midiClockCount"] = midi_state ? midi_state.clock_count : 0
        uniforms["audioWaveform"] = audio_state ? audio_state.waveform : Array.new(128, 0.0)
        uniforms["audioSpectrum"] = audio_state ? audio_state.spectrum : Array.new(128, 0.0)
      end
      external_textures = {}
      if REACTIVE_EFFECT_IDS.include?(effect_id) && pass_input_names["midiNoteGrid"]
        grid = midi_state ? midi_state.note_grid : Array.new(128 * 16 * 4, 0.0)
        external_textures["midiNoteGrid"] =
          NoisemakerCpu::ExternalInput.external_data_surface(grid, 128, 16, "rgba32f")
      end
      mesh_names = pass_input_names.keys.select { |n| n.start_with?("global_mesh0_") }
      unless mesh_names.empty?
        # With no meshData, bind the zero mesh upstream samples before an upload.
        mesh_data = external_inputs["meshData"] || NoisemakerCpu::ExternalInput.empty_mesh_data

        tex_width = mesh_data["texWidth"] || MESH_TEX_WIDTH
        tex_height = mesh_data["texHeight"] || MESH_TEX_HEIGHT
        if mesh_names.include?("global_mesh0_positions")
          external_textures["global_mesh0_positions"] =
            NoisemakerCpu::ExternalInput.external_data_surface(mesh_data["positionData"], tex_width, tex_height)
        end
        if mesh_names.include?("global_mesh0_normals")
          external_textures["global_mesh0_normals"] =
            NoisemakerCpu::ExternalInput.external_data_surface(mesh_data["normalData"], tex_width, tex_height)
        end
        if mesh_names.include?("global_mesh0_uvs")
          external_textures["global_mesh0_uvs"] =
            NoisemakerCpu::ExternalInput.external_data_surface(mesh_data["uvData"], tex_width, tex_height)
        end
      end

      rt = NoisemakerCpu::Runtime.new
      result = nil
      attachments = {} # attach-name -> Surface produced by an earlier pass

      # One-shot CPU-generated textures declared but not produced by any pass
      # (fibers/scratches/strayHair overlayTex): generate and bind up front.
      if NoisemakerCpu::OverlayGen.is_overlay_effect(effect_id)
        produced = {}
        (eff["passes"] || []).each do |pp|
          (pp["outputs"] || {}).each_value { |v| produced[v] = 1 }
        end
        (eff["textures"] || {}).keys.sort.each do |tname|
          next unless tname == "overlayTex" && !produced[tname] && !surface_params.key?(tname)

          gen = {}
          ["seed", "density"].each do |pn|
            next unless eff["params"].key?(pn)

            gp = eff["params"][pn]
            gen[pn] = (pn == "seed" && !params.key?("seed")) ? _coerce(gp, seed) : _coerce_param(gp, params[pn], time)
          end
          attachments[tname] = NoisemakerCpu::OverlayGen.render_worm_overlay(effect_id, width, height, gen)
        end
      end

      # Texture filtering must match the oracle: only the declared external
      # texture is 'linear'; every pooled surface stays 'nearest' (decisive
      # for warp effects sampling at fractional coordinates).
      external_tex = eff["externalTexture"]

      # Consumed internal scratch textures: a declared texture that one pass
      # consumes and a later pass produces (synth/roll's _rollFb) is
      # pre-created cleared, like the upstream pre-created feedback
      # attachment (renderer.js initializeCanonicalResources: produced &&
      # consumed && '_' names are no longer skipped).
      produced = {}
      consumed = {}
      (eff["passes"] || []).each do |pp|
        (pp["outputs"] || {}).each_value { |v| produced[v] = 1 }
        (pp["inputs"] || {}).each_value { |v| consumed[v] = 1 }
      end
      (eff["textures"] || {}).keys.each do |tname|
        next if attachments.key?(tname) || surface_params.key?(tname)
        next unless tname.start_with?("_") && produced[tname] && consumed[tname]

        attachments[tname] = _destination(eff, tname, params, width, height)
      end

      (eff["passes"] || []).each do |p|
        # Pass-level uniform aliases: the definition may expose a param under
        # one name while this pass's GLSL declares another.
        pass_uniforms = uniforms.dup
        (p["uniforms"] || {}).keys.sort.each do |glsl_name|
          param_name = p["uniforms"][glsl_name]
          if effect_uniforms.key?(param_name)
            pass_uniforms[glsl_name] = effect_uniforms[param_name]
          elsif uniforms.key?(param_name)
            pass_uniforms[glsl_name] = uniforms[param_name]
          end
        end
        # The authority resolves pass.repeat against the pass's uniforms and
        # runs the pass that many times per frame, each iteration reading the
        # previous iteration's output through the re-bound textures (the
        # ping-pong the global_ state textures rely on; the CPU authority's
        # runCanonicalEffectSync). Watercolor's wcSimplify (repeat: 2) is the
        # only non-iterated effect that reaches this path.
        repeat = _repeat_count(p, pass_uniforms)
        next unless repeat.positive?

        repeat.times do
          textures = {}
          surface_params.keys.sort.each do |sampler|
            surf = surface_params[sampler]
            next if surf.nil?

            surf.filter((!external_tex.nil? && sampler == external_tex) ? "linear" : "nearest")
            textures[sampler] = surf
          end
          (p["inputs"] || {}).keys.sort.each do |sampler_name|
            source = p["inputs"][sampler_name]
            # An earlier pass's named attachment wins over a same-named
            # external input; external-input data textures (midiNoteGrid,
            # global_mesh0_*) bind from renderOptions.externalInputs.
            surf = attachments[source] || inputs[source] || surface_params[source] ||
              external_textures[source] || inputs[sampler_name] || result
            next if surf.nil?

            surf.filter((!external_tex.nil? && sampler_name == external_tex) ? "linear" : "nearest")
            textures[sampler_name] = surf
          end
          # Sorted for determinism: every current pass has at most one output,
          # but hash order must never pick the format-defining attachment.
          out_names = (p["outputs"] || {}).keys.sort.map { |k| p["outputs"][k] }
          destination_name = out_names[0] || "outputTex"
          dest = _destination(eff, destination_name, params, width, height, pass: p)
          fmt = dest.format
          draw_op = p["drawMode"] ? NoisemakerCpu::DrawOps.get_draw_op(effect_id, p["program"]) : nil
          if p["drawMode"] == "triangles"
            # CPU triangle-mesh rasterizer (render/meshRender): fresh
            # destination seeds from the prior same-name attachment (the clear
            # pass output) or clears, then the hand-ported adapter rasterizes
            # the external mesh data (renderer.js drawMode 'triangles' branch).
            raise "#{effect_id} pass \"#{p['name']}\" has no fragment output" if out_names.empty?

            adapter = NoisemakerCpu::MeshRender.get_adapter(effect_id, p["program"])
            raise "Missing CPU mesh adapter \"#{effect_id}:#{p['program']}\"" unless adapter

            previous = attachments[out_names[0]]
            dest.data.replace(previous.data) if previous && previous.data.length == dest.data.length
            result = dest
            adapter.call(result, pass_uniforms, external_inputs)
          elsif draw_op
            # CPU-only draw op (e.g. point-scatter): fresh destination seeds
            # from the prior same-name attachment (accumulator) or clears.
            src_name = (p["inputs"] || {}).keys.sort.map { |k| p["inputs"][k] }.first
            src_name = "inputTex" if src_name.nil?
            src = textures[src_name] || textures["inputTex"] || blank
            result = dest
            prev = out_names.empty? ? nil : attachments[out_names[0]]
            result.data.replace(prev.data) if !prev.nil? && prev.data.length == result.data.length
            draw_op.call(src, result, pass_uniforms)
          else
            pass_uniforms = pass_uniforms.merge(
              "resolution" => [0.0 + dest.width, 0.0 + dest.height]
            )
            ctx = NoisemakerCpu::Ctx.new(
              rt: rt,
              uniforms: pass_uniforms,
              textures: textures,
              resolution: [0.0 + dest.width, 0.0 + dest.height],
              time: time,
              seed: seed,
              blank: blank
            )
            compiled = _kernel_for(p["key"])
            kernel = compiled[:kernel]
            adapter = NoisemakerCpu::Adapters.get_adapter(effect_id, p["program"])
            kernel = adapter.call(rt, compiled) if adapter
            result =
              if compiled[:uses_derivatives]
                NoisemakerCpu::PassRunner.run_pass_deriv(kernel, ctx, dest.width, dest.height)
              else
                NoisemakerCpu::PassRunner.run_pass(kernel, ctx, dest.width, dest.height)
              end
          end
          # Quantize the pass output to its declared texture format.
          NoisemakerCpu::TextureFormat.quantize_texture(result, fmt)
          out_names.each { |name| attachments[name] = result }
        end
      end
      result
    end

    # ---- Polymorphic DSL rendering (port of renderer.py render_dsl tail) ----

    # Turn a compiled surface binding into a Surface (or nil for unbound):
    # '@current' is the chain's current image, ['surface', 'oN'] a named
    # surface that must already have been written.
    def self._resolve_surface_marker(marker, current, surfaces)
      return nil if marker.nil?
      return _chain_bundle(current)["image"] if !marker.is_a?(Array) && marker == "@current"

      name = marker[1]
      surf = surfaces[name]
      raise "Surface #{name} has not been written" if surf.nil?

      surf
    end

    # Mirror the JS renderer's per-step binding: the chain's current image is
    # the effect's inputTex; each surface param is bound by param name (the
    # path render_effect resolves), and external textures
    # (imageTex/textTex/named) pass straight through. Explicit surface args
    # and inputTex-defaults win over them.
    def self._run_effect_step(step, current, surfaces, external_textures, width, height, seed, time,
      external_inputs: nil, particle_surfaces: nil)
      inputs = _iteration_step_inputs(
        step, current, surfaces, external_textures, particle_surfaces: particle_surfaces
      )
      render_effect(
        step["effect_id"], step["params"], inputs,
        width: width, height: height, seed: seed, time: time,
        external_inputs: external_inputs
      )
    end

    # Resolve heightTex/diffuseTex set on a particle pipeline owner (render/pointsEmit)
    # so downstream behaviors inherit them when omitted without leaking overrides.
    def self._particle_forwarded_surfaces(step, current, surfaces)
      forwarded = {}
      step_surfaces = step["surfaces"] || {}
      %w[heightTex diffuseTex].each do |name|
        next unless step_surfaces.key?(name)

        surf = _resolve_surface_marker(step_surfaces[name], current, surfaces)
        forwarded[name] = surf unless surf.nil?
      end
      forwarded
    end

    def self._iteration_step_inputs(step, current, surfaces, external_textures, particle_surfaces: nil)
      inputs = (external_textures || {}).dup
      bundle = _chain_bundle(current)
      inputs["inputTex"] = bundle["image"] unless bundle["image"].nil?
      inputs["inputTex3d"] = bundle["volume"] unless bundle["volume"].nil?
      inputs["inputGeo"] = bundle["geometry"] unless bundle["geometry"].nil?
      step_surfaces = step["surfaces"] || {}
      step_surfaces.keys.sort.each do |name|
        surface = _resolve_surface_marker(step_surfaces[name], current, surfaces)
        inputs[name] = surface
      end
      if particle_surfaces.is_a?(Hash) && !particle_surfaces.empty?
        params_def = (step.dig("definition", "params") || {})
        explicit = step["explicit_params"]
        inline_target = step["inline_surface_target"]
        %w[heightTex diffuseTex].each do |name|
          spec = params_def[name]
          next unless spec.is_a?(Hash) && spec["type"] == "surface"
          next unless particle_surfaces.key?(name)
          next if inline_target == name
          if explicit.is_a?(Hash)
            next if explicit[name]
          elsif step_surfaces.key?(name)
            next
          end

          inputs[name] = particle_surfaces[name]
        end
      end
      inputs
    end

    def self._render_iteration_group(group, group_input, surfaces, external_textures, width, height, seed, time, chain_resources)
      # The authority runs the group's steps in chain order. The iterationCount
      # owner is the group's iterated effect (the merged flow3d group's noise3d
      # input is not iterated and carries no group count); the shared stateSize
      # still comes from the group's first step and reaches every later step's
      # texture sizing and uniforms.
      owner_step = group["steps"].find { |step| step.dig("definition", "iterated") == true } ||
                   group["steps"][0]
      owner_index = group["steps"].index(owner_step)
      # A particle group's owner is its pointsEmit step, which an animated input
      # generator may precede (upstream groupOwnerStateSize): the shared stateSize
      # comes from the step that declares `global_xyz`, not from the group's first
      # step.
      owner_size = nil
      particle_surfaces = nil
      if group["steps"].length > 1
        owner_state_step = group["steps"].find do |step|
          (step.dig("definition", "textures") || {}).key?("global_xyz")
        end || group["steps"][0]
        owner_size =
          if owner_state_step["params"].key?("stateSize")
            owner_state_step["params"]["stateSize"]
          else
            spec = (owner_state_step.dig("definition", "params") || {})["stateSize"]
            spec.is_a?(Hash) && spec.key?("default") ? spec["default"] : nil
          end
      end
      states = []
      group["steps"].each_with_index do |step, index|
        is_particle_owner = (step.dig("definition", "textures") || {}).key?("global_xyz")
        if is_particle_owner
          particle_surfaces = _particle_forwarded_surfaces(step, group_input, surfaces)
        end
        inherited = is_particle_owner ? nil : particle_surfaces
        inputs = _iteration_step_inputs(step, group_input, surfaces, external_textures, particle_surfaces: inherited)
        if index.zero?
          states << _initialize_iteration_state(
            step["definition"], step["params"], inputs, seed, width, height, time: time
          )
          owner_size = states[0]["params"]["stateSize"] if group["steps"].length > 1
        else
          states << _initialize_iteration_state(
            step["definition"], step["params"], inputs, seed, width, height,
            owner_state_size: owner_size, time: time
          )
        end
      end

      count_params = (states[owner_index]["params"] || {}).merge(owner_step["params"] || {})
      count = _iterated_count(owner_step["definition"], count_params)
      if count <= 0 && group_input
        bundle = _chain_bundle(group_input)
        return group_input.clone unless _chain_bundle?(group_input)

        return {
          "image" => bundle["image"]&.clone, "volume" => bundle["volume"]&.clone,
          "geometry" => bundle["geometry"]&.clone, "volumeSize" => bundle["volumeSize"],
        }
      end
      return NoisemakerCpu::Surface.new(width, height) if count <= 0

      group_resources = {}
      if group["loop"]
        # A loop group can open with its own animated generator (upstream's
        # withAnimatedInput), so the chain has no current image yet; the
        # accumulator then takes the chain's render size.
        image = group_input.nil? ? nil : _chain_bundle(group_input)["image"]
        if image.nil?
          unless group["steps"].first && group["steps"].first.dig("definition", "kind") == "generator"
            raise "Loop iteration group requires an image input"
          end
          image = NoisemakerCpu::Surface.new(width, height)
        end

        # Upstream scopes the loop accumulator by chain (a global that different
        # effects share keeps its chain scope), so a second loop region in the
        # same chain continues the first region's feedback surface instead of a
        # zeroed one. An inherited surface of the wrong size (cannot arise in one
        # chain's image stream, but guarded) is discarded and re-created.
        inherited = chain_resources && chain_resources["global_accum"]
        if inherited && (inherited.width != image.width || inherited.height != image.height)
          chain_resources.delete("global_accum")
        elsif inherited
          chain_resources.delete("global_accum")
          group_resources["global_accum"] = inherited
        end
        unless group_resources.key?("global_accum")
          accum = NoisemakerCpu::Surface.new(image.width, image.height)
          accum.format = image.format
          group_resources["global_accum"] = accum
        end
      end
      result = nil
      count.times do |index|
        step_input = group_input
        iteration_time = NoisemakerCpu::Iteration.time_for(time, count, index)
        states.each do |state|
          step_input = _run_iteration_step(
            state, step_input, states: states, group_resources: group_resources,
            width: width, height: height, seed: seed, time: iteration_time, frame: index,
            delta_time: NoisemakerCpu::Iteration::DELTA_TIME
          )
        end
        result = step_input
      end
      # The loop accumulator is chain-scoped: hand it to the chain's next loop
      # region instead of releasing it with the group's other scratch resources.
      accum = group_resources.delete("global_accum")
      chain_resources["global_accum"] = accum if chain_resources && accum
      result
    end

    # Run one compiled chain and return its final value. A step's `inline_chains`
    # (chain arguments such as `tex: solid(color: #f00)`) run before the iteration
    # group that holds the step, and each writes the hidden surface that the step's
    # argument names. Upstream compiles those chains into steps directly ahead of the
    # consuming effect; they read nothing that the group itself writes.
    # The built-in surface I/O steps. read3d starts a chain bundle from a stored
    # volume and geometry; write3d stores the current bundle's volume and geometry
    # under its two names (`none` stores nothing) and passes the chain through, as
    # upstream's `_write3d` blits and passes through.
    def self._render_chain(chain, surfaces, external_textures, width, height, seed, time, external_inputs)
      # The chain-scoped resource map carries the loop accumulator across the
      # chain's loop regions, matching upstream's chain-scoped shared globals.
      # Each inline chain argument is its own chain scope (fresh map inside the
      # recursive call).
      chain_resources = {}
      current = nil
      steps = chain["steps"].map do |step|
        next step unless step["kind"] == "effect"

        step.merge("definition" => meta["effects"].fetch(step["effect_id"]))
      end
      NoisemakerCpu::Iteration.compute_groups(steps).each do |group|
        step = group["steps"][0]
        case step["kind"]
        when "read"
          current = surfaces[step["surface"]]
          raise "Surface #{step['surface']} has not been written" if current.nil?
        when "read3d"
          volume = surfaces[step["volume"]]
          raise "Surface #{step['volume']} has not been written" if volume.nil?

          current = {
            "image" => nil, "volume" => volume, "geometry" => surfaces[step["geometry"]],
            "volumeSize" => volume.width,
          }
        when "write"
          image = _chain_bundle(current)["image"]
          raise "write(surface) requires a current image" if image.nil?

          surfaces[step["surface"]] = image
        when "write3d"
          bundle = _chain_bundle(current)
          surfaces[step["volume"]] = bundle["volume"] if step["volume"] != "none" && bundle["volume"]
          surfaces[step["geometry"]] = bundle["geometry"] if step["geometry"] != "none" && bundle["geometry"]
        else
          group["steps"].each do |effect_step|
            (effect_step["inline_chains"] || []).each do |inline|
              value = _render_chain(
                inline["chain"], surfaces, external_textures, width, height, seed, time, external_inputs
              )
              image = _chain_bundle(value)["image"]
              raise "write(surface) requires a current image" if image.nil?

              surfaces[inline["surface"]] = image
            end
          end
          if group["iterated"]
            current = _render_iteration_group(
              group, current, surfaces, external_textures, width, height, seed, time, chain_resources
            )
          else
            particle_surfaces = nil
            group["steps"].each do |effect_step|
              is_particle_owner = (effect_step.dig("definition", "textures") || {}).key?("global_xyz")
              if is_particle_owner
                particle_surfaces = _particle_forwarded_surfaces(effect_step, current, surfaces)
              end
              inherited = is_particle_owner ? nil : particle_surfaces
              current = _run_effect_step(
                effect_step, current, surfaces, external_textures, width, height, seed, time,
                external_inputs: external_inputs, particle_surfaces: inherited
              )
            end
          end
        end
      end
      current
    end

    # Render a Polymorphic DSL program on the CPU -- the Ruby counterpart of
    # noisemaker-cpu's CpuRenderer.render(). Compiles the program to a plan,
    # then threads each chain's `current` surface through read/write/read3d/
    # write3d/effect steps over a named-surface map (o0..o7, volN/geoN, inline:N),
    # running one render_effect per effect step.
    def self.render_dsl(source, width: 512, height: 512, seed: 1, time: 0.0, external_textures: nil,
      seed_surfaces: nil, external_inputs: nil, legacy_shaders_provider: :default)
      ast = NoisemakerCpu::DSL.parse_dsl(source)
      unless ast["shaders"].nil?
        edition = NoisemakerCpu::Legacy1x.resolve(ast["shaders"], provider: legacy_shaders_provider)
        if edition.nil?
          raise "No 1.x shader edition available to render 'shaders #{ast['shaders']}'"
        end

        return NoisemakerCpu::Legacy1x.with_edition(edition) do
          surfaces = (seed_surfaces || {}).dup
          plan = NoisemakerCpu::DSL.compile_dsl(source, edition["effects"], { "_resolved_legacy_edition" => edition })
          plan["chains"].each do |chain|
            _render_chain(chain, surfaces, external_textures, width, height, seed, time, external_inputs)
          end
          rendered = surfaces[plan["render_surface"]]
          raise "Surface #{plan['render_surface']} has not been written" if rendered.nil?

          rendered
        end
      end

      surfaces = (seed_surfaces || {}).dup
      plan = NoisemakerCpu::DSL.compile_dsl(source, meta["effects"])
      plan["chains"].each do |chain|
        _render_chain(chain, surfaces, external_textures, width, height, seed, time, external_inputs)
      end
      rendered = surfaces[plan["render_surface"]]
      raise "Surface #{plan['render_surface']} has not been written" if rendered.nil?

      # The rendered surface is the chain's output image; the 8-bit grid is
      # applied by the sink (to_rgba8 / PNG encode), not in place here.
      rendered
    end
  end

  class CpuRenderer
    attr_reader :sink_manager

    # Pass an isolated sink failure to the sink that threw it. A sink opts in
    # with an optional on_error(error) method, for example to end an output
    # whose new size it cannot send. Rendering and the other sinks continue
    # either way. `onError` is accepted under the engine's own name.
    SINK_ERROR_METHODS = %i[on_error onError].freeze

    def self.report_sink_error(error, sink)
      name = SINK_ERROR_METHODS.find { |candidate| sink.respond_to?(candidate) }
      sink.public_send(name, error) if name
    end

    def self.key_of(step, step_index)
      return nil unless step.is_a?(Hash) && step["kind"] == "effect"

      element_id = step["element_id"]
      if element_id.is_a?(String) && !element_id.empty?
        op = step["effect_id"]
        op = op.tr("/", ".") if op.is_a?(String)
        return op ? "id_#{element_id}@#{op}" : "id_#{element_id}"
      end
      "node_#{step_index}"
    end

    def state_keys_of(step, step_index, effect_spec = nil)
      prefix = self.class.key_of(step, step_index)
      return nil if prefix.nil?

      spec = effect_spec || NoisemakerCpu::Renderer.meta["effects"][step["effect_id"]]
      return {} unless spec.is_a?(Hash)

      (spec["textures"] || {}).keys.each_with_object({}) do |tex_name, result|
        result[tex_name] = "#{prefix}_#{tex_name}"
      end
    end

    def initialize(on_sink_error: nil)
      on_sink_error ||=
        ->(error, sink) { NoisemakerCpu::CpuRenderer.report_sink_error(error, sink) }
      @sink_manager = NoisemakerCpu::SinkManager.new(on_error: on_sink_error)
      @sink_descriptor = {
        "width" => 0, "height" => 0, "format" => "rgba8unorm",
        "colorSpace" => "srgb", "alphaMode" => "straight", "fps" => 60
      }
      @sinks_configured = false
    end

    def add_sink(sink)
      @sink_manager.add(sink)
    end

    def should_defer_render
      @sink_manager.should_defer_render
    end
    alias shouldDeferRender should_defer_render

    def create_frame_export_queue(slots: 3, on_error: nil)
      NoisemakerCpu::FrameExportQueue.new(
        NoisemakerCpu::CpuFrameExportAdapter.new, slots: slots, on_error: on_error
      )
    end

    def render(source, width: 512, height: 512, seed: 1, time: 0.0,
      external_textures: nil, seed_surfaces: nil, presentation_timestamp: nil)
      validate_options(width, height, seed, time)
      configure_sinks(width, height)
      result = NoisemakerCpu::Renderer.render_dsl(
        source, width: width, height: height, seed: seed, time: time,
        external_textures: external_textures, seed_surfaces: seed_surfaces
      )
      timestamp = presentation_timestamp.nil? ? monotonic_milliseconds : presentation_timestamp
      @sink_manager.submit(result, timestamp)
      result
    end

    def dispose
      @sink_manager.close
    end

    private

    def validate_options(width, height, seed, time)
      raise ArgumentError, "width must be a positive integer" unless width.is_a?(Integer) && width.positive?
      raise ArgumentError, "height must be a positive integer" unless height.is_a?(Integer) && height.positive?
      unless time.is_a?(Numeric) && time.real? && time.to_f.finite?
        raise TypeError, "time must be finite"
      end
      raise TypeError, "seed must be an integer" unless seed.is_a?(Integer)
    end

    def configure_sinks(width, height)
      unchanged = @sink_descriptor["width"] == width && @sink_descriptor["height"] == height
      return if @sinks_configured && unchanged

      @sink_descriptor["width"] = width
      @sink_descriptor["height"] = height
      @sinks_configured = true
      @sink_manager.configure(@sink_descriptor)
    end

    def monotonic_milliseconds
      Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1000.0
    end
  end
end
