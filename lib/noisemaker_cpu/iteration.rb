# frozen_string_literal: true

module NoisemakerCpu
  module Iteration
    PARTICLE_STATE_PATTERN = /\Aglobal_(?:xyz|vel|rgba|life_data)\z|\Aglobal_.*_trail\z|\Aglobal_[a-z]+_base_color\z/
    LEGACY_MESH_GLOBAL_PATTERN = /\Aglobal_mesh\d+_(?:positions|normals)\z/
    SHARED_PARTICLE_RESOURCES = %w[global_xyz global_vel global_rgba].freeze
    DELTA_TIME = 1.0 / 600

    def self.particle_state_name?(name)
      name.is_a?(String) && PARTICLE_STATE_PATTERN.match?(name)
    end

    # Look up a declared cooperating-group entry covering `tex_name`.
    # Effects share a `global_*` texture only when they declare the same group
    # and resource in `cooperatingGroups` (or, strictly for pre-metadata built-in
    # `points`/`render` definitions, belong to the built-in particle/loop/mesh families).
    def self.cooperating_group_for(definition, tex_name)
      return nil unless definition.is_a?(Hash) && tex_name.is_a?(String)

      groups = definition["cooperatingGroups"]
      return nil unless groups.is_a?(Array)

      groups.find do |entry|
        entry.is_a?(Hash) && entry["resources"].is_a?(Hash) && entry["resources"].key?(tex_name)
      end
    end

    def self._allows_legacy_builtin_group_inference?(definition)
      return false unless definition.is_a?(Hash)
      return false if !definition["cooperatingGroups"].nil? ||
                      !definition["format"].nil? ||
                      !definition["tiling"].nil? ||
                      !definition["loopLevel"].nil?

      %w[points render].include?(definition["namespace"])
    end

    def self.shared_global_texture?(definition, tex_name, legacy_1x: false)
      return false unless tex_name.is_a?(String) && tex_name.start_with?("global_")
      if legacy_1x
        return tex_name == "global_accum" || particle_state_name?(tex_name) || LEGACY_MESH_GLOBAL_PATTERN.match?(tex_name)
      end
      return false unless definition.is_a?(Hash)
      return !cooperating_group_for(definition, tex_name).nil? if definition["cooperatingGroups"].is_a?(Array)
      return false unless _allows_legacy_builtin_group_inference?(definition)

      return true if SHARED_PARTICLE_RESOURCES.include?(tex_name)
      return %w[begin end].include?(definition["loopRole"]) if tex_name == "global_accum"

      LEGACY_MESH_GLOBAL_PATTERN.match?(tex_name)
    end

    def self.wrap01(value)
      ((value % 1) + 1) % 1
    end

    # The built-in surface I/O steps: read/write for images, read3d/write3d for a
    # volume and its geometry.
    def self.surface_io?(step)
      %w[read write read3d write3d].include?(step["kind"])
    end

    # The authority's steps always carry every defaulted parameter, so a
    # missing `speed` means "the definition default applies". Recover it from
    # the definition for steps whose params hold only the authored arguments.
    def self._param_default(step, name)
      params = step["params"] || {}
      return params[name] if params.key?(name)

      spec = ((step["definition"] || {})["params"] || {})[name]
      spec.is_a?(Hash) ? spec["default"] : nil
    end

    def self._animated_image_generator?(step)
      definition = step["definition"] || {}
      speed = _param_default(step, "speed")
      definition["kind"] == "generator" && (definition["domain"] || "image") == "image" &&
        definition["iterated"] != true &&
        !speed.nil? && !(speed.is_a?(Numeric) && speed.zero?)
    end

    def self.time_for(render_time, iteration_count, index)
      wrap01(render_time - ((iteration_count - 1 - index) * DELTA_TIME))
    end

    def self.compute_groups(steps)
      groups = []
      open_group = nil
      open_loop = nil
      close_group = lambda do
        next if open_group.nil?

        groups << open_group
        open_group = nil
      end

      steps.each do |step|
        if open_loop
          raise "Loop iteration group cannot cross a read/write boundary" if surface_io?(step)
          raise "Nested loop iteration groups are not supported" if step.dig("definition", "loopRole") == "begin"

          open_loop["steps"] << step
          if step.dig("definition", "loopRole") == "end"
            # An animated image generator that directly precedes a positive
            # loop group joins it, so the group re-renders it at each rewound
            # iteration time (src/runtime/iteration.js withAnimatedInput).
            loop_steps = open_loop["steps"]
            previous = groups.last
            requested = _param_default(loop_steps[0], "iterationCount")
            positive = requested.is_a?(Numeric) ? requested > 0 : true
            if positive && previous && previous["steps"].length == 1 && previous["iterated"] != true &&
               _animated_image_generator?(previous["steps"][0])
              groups.pop
              loop_steps = [previous["steps"][0], *loop_steps]
            end
            groups << { "steps" => loop_steps, "iterated" => true, "loop" => true }
            open_loop = nil
          end
          next
        end
        if surface_io?(step)
          close_group.call
          groups << { "steps" => [step], "iterated" => false }
          next
        end

        definition = step["definition"] || {}
        raise "loopEnd has no matching loopBegin" if definition["loopRole"] == "end"
        if definition["loopRole"] == "begin"
          close_group.call
          open_loop = { "steps" => [step], "iterated" => true, "loop" => true }
          next
        end

        declares_xyz = (definition["textures"] || {}).key?("global_xyz")
        if declares_xyz
          close_group.call
          # The authority renders the whole chain every frame, and pointsEmit colors
          # each agent it spawns from its input at that frame's time. An animated
          # image generator that feeds the group therefore re-runs with it, once per
          # iteration.
          previous = groups.last
          if (step["params"] || {})["iterationCount"].to_f > 0 && previous &&
             previous["steps"].length == 1 && previous["iterated"] != true &&
             _animated_image_generator?(previous["steps"][0])
            groups.pop
            open_group = { "steps" => [previous["steps"][0], step], "iterated" => definition["iterated"] == true }
            next
          end
          open_group = { "steps" => [step], "iterated" => definition["iterated"] == true }
          next
        end

        references_state = (definition["passes"] || []).any? do |pass|
          values = (pass["inputs"] || {}).values + (pass["outputs"] || {}).values
          values.any? { |name| particle_state_name?(name) }
        end
        if open_group && references_state
          open_group["steps"] << step
          next
        end

        # The authority re-runs animated noise3d before every flow3d tick
        # (noisemaker-for-cpu src/runtime/iteration.js): a flow3d step with a
        # positive iterationCount that directly follows a lone synth3d/noise3d
        # step joins it as one iterated group when that noise3d is animated
        # (a `speed` param of 0 keeps both steps independent). `effect_id`
        # carries the id the JS authority stores on `definition.id`, and a
        # missing speed param stays animated, matching the JS `!== 0` check.
        previous = groups.last
        previous_step = previous && previous["steps"][0]
        speed = previous_step && (previous_step["params"] || {})["speed"]
        flow3d_merge = open_group.nil? &&
                       step["effect_id"] == "filter3d/flow3d" &&
                       (step["params"] || {})["iterationCount"].to_f > 0 &&
                       previous_step && previous["steps"].length == 1 &&
                       previous_step["effect_id"] == "synth3d/noise3d" &&
                       !(speed.is_a?(Numeric) && speed.zero?)
        if flow3d_merge
          groups.pop
          groups << { "steps" => [previous["steps"][0], step], "iterated" => true }
          next
        end

        close_group.call
        groups << { "steps" => [step], "iterated" => definition["iterated"] == true }
      end
      raise "loopBegin has no matching loopEnd" if open_loop

      close_group.call
      groups
    end
  end
end
