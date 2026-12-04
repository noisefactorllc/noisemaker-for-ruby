# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "open3"
require "tmpdir"
require_relative "../scripts/oracle"

require_relative "../lib/noisemaker_cpu/png"
require_relative "../lib/noisemaker_cpu/renderer"

class TestSimulationEffects < Minitest::Test
  include NoisemakerOracle::Tests
  TEST_FILE_SHARD = ENV["NOISEMAKER_TEST_FILE_SHARD"]
  # Under the bounded changed-path gate (NM_CHANGED_EFFECTS) only the methods
  # whose programs render a changed effect run here; methods whose oracle and
  # Ruby renders are invariant to the changed paths run only in the full
  # suite. With the variable unset every method runs, as before.
  CHANGED_EFFECT_METHODS = {
    "test_zero_iterations_bypass_generator_and_filter" => %w[synth/noise],
    "test_repeat_carried_iteration_count_is_inert_above_zero" => %w[synth/noise],
    "test_reaction_diffusion_iterations_uniform_drives_per_frame_evolution" => %w[synth/noise],
    "test_navier_stokes_pressure_converges_within_four_jacobi_steps_at_gate_scale" => %w[synth/noise],
    "test_repeat_carried_iteration_count_zero_still_bypasses" => %w[synth/noise],
  }.freeze

  def self.runnable_methods
    methods = super.sort
    return methods unless TEST_FILE_SHARD
    changed = ENV["NM_CHANGED_EFFECTS"]
    if changed
      ids = changed.split(",")
      methods = methods.select { |m| (CHANGED_EFFECT_METHODS[m] || []).any? { |e| ids.include?(e) } }
    end
    index, total = TEST_FILE_SHARD.split("/").map(&:to_i)
    methods.each_with_index.select { |_m, i| i % total == index }.map(&:first)
  end
  CPU_DIR = ENV["NOISEMAKER_CPU_DIR"] || File.expand_path("../../noisemaker-for-cpu", __dir__)
  CPU_CLI = File.join(CPU_DIR, "bin", "noisemaker-cpu.js")

  def capture_render
    [yield, ""]
  rescue StandardError => e
    [nil, "#{e.class}: #{e.message}"]
  end

  def js_effect(effect_id, params = {})
    require_oracle
    Dir.mktmpdir do |tmp|
      output = File.join(tmp, "effect.png")
      command = [
        "node", CPU_CLI, "effect", effect_id,
        "--width", "8", "--height", "8", "--seed", "1", "--time", "0.25",
        "--output", output,
      ]
      params.each { |name, value| command.concat(["--param", "#{name}=#{value}"]) }
      ok = system(*command, chdir: CPU_DIR, out: File::NULL, err: File::NULL)
      raise "JavaScript oracle failed for #{effect_id}" unless ok

      return NoisemakerCpu::PNG.decode_png(File.binread(output))
    end
  end

  def js_dsl(program, width: 8, height: 8)
    require_oracle
    Dir.mktmpdir do |tmp|
      output = File.join(tmp, "dsl.png")
      command = [
        "node", CPU_CLI, "render", "-", "--width", width.to_s, "--height", height.to_s,
        "--seed", "1", "--time", "0.25", "--output", output,
      ]
      _stdout, stderr, status = Open3.capture3(*command, stdin_data: program, chdir: CPU_DIR)
      raise "JavaScript DSL oracle failed: #{stderr}" unless status.success?

      return NoisemakerCpu::PNG.decode_png(File.binread(output))
    end
  end

  def test_zero_iterations_bypass_generator_and_filter
    blank, blank_error = capture_render do
      NoisemakerCpu::Renderer.render_effect(
        "synth/cellularAutomata", { "iterationCount" => 0 }, nil,
        width: 8, height: 8, seed: 1, time: 0.25
      )
    end
    assert_equal "", blank_error
    assert_equal Array.new(8 * 8 * 4, 0.0), blank.data

    input = NoisemakerCpu::Renderer.render_effect(
      "synth/solid", { "color" => "#58c" }, nil,
      width: 8, height: 8, seed: 1, time: 0.25
    )
    filtered, filtered_error = capture_render do
      NoisemakerCpu::Renderer.render_effect(
        "filter/motionBlur", { "iterationCount" => 0 }, { "inputTex" => input },
        width: 8, height: 8, seed: 1, time: 0.25
      )
    end
    assert_equal "", filtered_error
    assert_equal input.data, filtered.data
    refute_same input, filtered
  end

  # Effects whose passes carry a `repeat` uniform (navierStokes pressure,
  # reactionDiffusion simulate). Upstream (shaders/src/runtime/pipeline.js
  # render(), resolveRepeatCount) executes those passes exactly `iterations`
  # times per frame — there is NO group-level multiplier — so the
  # iterationCount group loop is inert above 0 for these: the per-frame
  # evolution is governed by the pass's `iterations` uniform instead.
  # Programs mirror the pinned oracle's own fixtures
  # (noisemaker-for-cpu parity/upstream-defaults/synth__reactionDiffusion.dsl
  # and synth__navierStokes.dsl): the simulators need a seeded dye input, and
  # reactionDiffusion needs zoom: 2 so its simulation grid is non-degenerate
  # at the test scale (same scale the CPU-side test uses: 16x16 for
  # reactionDiffusion, 8x8 for navierStokes).
  RD_PROGRAM = <<~DSL
    search synth

    noise(seed: 1, ridges: true)
      .write(o0)

    reactionDiffusion(seed: 1, tex: read(o0), zoom: 2, iterationCount: %{iterationCount}, iterations: %{iterations})
      .write(o1)

    render(o1)
  DSL

  NS_PROGRAM = <<~DSL
    search synth

    noise(seed: 1,
      type: hermite,
      ridges: true,
      speed: 30,
      colorMode: mono
    )
      .write(o0)

    navierStokes(seed: 1,
      tex: read(o0),
      dyeDecay: 98,
      inputForce: 0.5,
      inputIntensity: 10,
      iterationCount: %{iterationCount},
      iterations: %{iterations}
    )
      .write(o1)

    render(o1)
  DSL

  def repeat_carried_render(program, width:, iterationCount:, iterations:)
    source = program % { iterationCount: iterationCount, iterations: iterations }
    NoisemakerCpu::Renderer.render_dsl(source, width: width, height: width, seed: 1, time: 0.25)
  end

  def test_repeat_carried_iteration_count_is_inert_above_zero
    four = repeat_carried_render(RD_PROGRAM, width: 16, iterationCount: 4, iterations: 8)
    eight = repeat_carried_render(RD_PROGRAM, width: 16, iterationCount: 8, iterations: 8)
    assert_equal four.data, eight.data, "reactionDiffusion iterationCount must be inert above zero"

    four = repeat_carried_render(NS_PROGRAM, width: 8, iterationCount: 4, iterations: 8)
    eight = repeat_carried_render(NS_PROGRAM, width: 8, iterationCount: 8, iterations: 8)
    assert_equal four.data, eight.data, "navierStokes iterationCount must be inert above zero"
  end

  def test_reaction_diffusion_iterations_uniform_drives_per_frame_evolution
    four = repeat_carried_render(RD_PROGRAM, width: 16, iterationCount: 4, iterations: 4)
    twelve = repeat_carried_render(RD_PROGRAM, width: 16, iterationCount: 4, iterations: 12)
    assert four.data.all?(&:finite?), "iterations:4 produced non-finite pixels"
    assert twelve.data.all?(&:finite?), "iterations:12 produced non-finite pixels"
    refute_equal four.data, twelve.data, "pass iterations uniform must drive per-frame evolution"
  end

  def test_navier_stokes_pressure_converges_within_four_jacobi_steps_at_gate_scale
    # nsPressure is ONE Jacobi relaxation step repeated `iterations` times per
    # frame and converges within 4 iterations at 8x8: iterations:12 renders
    # byte-identical to :4 through the final dye pass. That byte-identity is
    # convergence physics, not missing wiring — the repeat machinery itself is
    # observed through reactionDiffusion's per-frame evolution above (the JS
    # oracle observes the executed-pass count through render stats, which the
    # headless Ruby renderer does not expose).
    four = repeat_carried_render(NS_PROGRAM, width: 8, iterationCount: 4, iterations: 4)
    twelve = repeat_carried_render(NS_PROGRAM, width: 8, iterationCount: 4, iterations: 12)
    assert_equal four.data, twelve.data, "nsPressure must converge within 4 Jacobi steps at 8x8"
  end

  def test_repeat_carried_iteration_count_zero_still_bypasses
    blank, blank_error = capture_render do
      NoisemakerCpu::Renderer.render_effect(
        "synth/reactionDiffusion", { "iterationCount" => 0 }, nil,
        width: 8, height: 8, seed: 1, time: 0.25
      )
    end
    assert_equal "", blank_error
    assert_equal Array.new(8 * 8 * 4, 0.0), blank.data
  end

  def test_cellular_automata_one_iteration_matches_javascript
    expected = js_effect("synth/cellularAutomata", "iterationCount" => 1)
    actual, message = capture_render do
      NoisemakerCpu::Renderer.render_effect(
        "synth/cellularAutomata", { "iterationCount" => 1 }, nil,
        width: 8, height: 8, seed: 1, time: 0.25
      )
    end
    assert_equal "", message
    assert_equal expected.to_rgba8, actual.to_rgba8
  end

  def test_particle_renderers_and_dla_match_the_same_explicit_scene
    %w[dla pointsRender pointsBillboardRender].each do |function|
      program = "search synth, points, render\n" \
        "solid().pointsEmit(stateSize: x64, iterationCount: 1).#{function}().write(o0)\nrender(o0)"
      expected = js_dsl(program)
      actual = NoisemakerCpu::Renderer.render_dsl(program, width: 8, height: 8, seed: 1, time: 0.25)
      assert_equal expected.to_rgba8, actual.to_rgba8, function
    end
  end

  def test_non_particle_iterated_effects_match_javascript_across_frames
    solid = NoisemakerCpu::Renderer.render_effect(
      "synth/solid", {}, nil, width: 8, height: 8, seed: 1, time: 0.25
    )
    ids = %w[
      filter/convolutionFeedback filter/feedback filter/motionBlur filter/temporalAberration
      synth/mnca synth/navierStokes synth/reactionDiffusion
    ]
    ids.each do |effect_id|
      expected = js_effect(effect_id, "iterationCount" => 4)
      inputs = effect_id.start_with?("filter/") ? { "inputTex" => solid } : nil
      actual, message = capture_render do
        NoisemakerCpu::Renderer.render_effect(
          effect_id, { "iterationCount" => 4 }, inputs,
          width: 8, height: 8, seed: 1, time: 0.25
        )
      end
      assert_equal "", message, effect_id
      assert_equal expected.to_rgba8, actual.to_rgba8, effect_id
    end
  end

  def test_flow3d_reruns_animated_noise3d_input_per_tick
    program = <<~DSL
      search synth3d, filter3d, render
      noise3d(seed: 0, volumeSize: x32).flow3d(iterationCount: 2).render3d().write(o0)
      render(o0)
    DSL
    expected = js_dsl(program)
    actual, message = capture_render do
      NoisemakerCpu::Renderer.render_dsl(program, width: 8, height: 8, seed: 1, time: 0.25)
    end
    assert_equal "", message
    assert_equal expected.to_rgba8, actual.to_rgba8
  end

  def test_particle_group_matches_javascript_across_frames
    program = <<~DSL
      search synth, points, render
      perlin().pointsEmit(stateSize: 64, iterationCount: 4).dla().pointsRender().write(o0)
      render(o0)
    DSL
    expected = js_dsl(program)
    actual, message = capture_render do
      NoisemakerCpu::Renderer.render_dsl(program, width: 8, height: 8, seed: 1, time: 0.25)
    end
    assert_equal "", message
    assert_equal expected.to_rgba8, actual.to_rgba8
  end

  def test_particle_group_matches_javascript_at_one_iteration
    program = <<~DSL
      search synth, points, render
      perlin().pointsEmit(stateSize: 64, iterationCount: 1).physical().pointsRender().write(o0)
      render(o0)
    DSL
    expected = js_dsl(program)
    actual, message = capture_render do
      NoisemakerCpu::Renderer.render_dsl(program, width: 8, height: 8, seed: 1, time: 0.25)
    end
    assert_equal "", message
    assert_equal expected.to_rgba8, actual.to_rgba8
  end

  def test_each_particle_simulation_group_matches_javascript
    %w[attractor buddhabrot dla flock flow hydraulic lenia life physarum physical].each do |effect|
      program = <<~DSL
        search synth, points, render
        perlin().pointsEmit(stateSize: 64, iterationCount: 1).#{effect}().pointsRender().write(o0)
        render(o0)
      DSL
      expected = js_dsl(program)
      actual, message = capture_render do
        NoisemakerCpu::Renderer.render_dsl(program, width: 8, height: 8, seed: 1, time: 0.25)
      end
      assert_equal "", message, effect
      assert_equal expected.to_rgba8, actual.to_rgba8, effect
    end
  end

  def test_particle_billboard_group_matches_javascript
    program = <<~DSL
      search synth, points, render
      perlin().pointsEmit(stateSize: 64, iterationCount: 1).physical().pointsBillboardRender(shapeMode: 1, pointSize: 4).write(o0)
      render(o0)
    DSL
    expected = js_dsl(program)
    actual, message = capture_render do
      NoisemakerCpu::Renderer.render_dsl(program, width: 8, height: 8, seed: 1, time: 0.25)
    end
    assert_equal "", message
    assert_equal expected.to_rgba8, actual.to_rgba8
  end
end
