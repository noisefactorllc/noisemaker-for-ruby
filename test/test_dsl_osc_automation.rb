# frozen_string_literal: true

# Mirror of test/dsl-osc-automation.test.js (noisemaker-cpu), assertion-for-
# assertion, adapted to Ruby/minitest: the `osc(...)` automation evaluator is
# asserted against the upstream oracle captured at the pinned revision
# (test/fixtures/osc-automation-golden.json), re-proven live against the
# pinned upstream tree when NM_REFERENCE_ROOT is available, plus DSL-level
# byte-parity, error, depth, and binding tests.

require "minitest/autorun"
require "json"
require "open3"
require "set"
require_relative "../lib/noisemaker_cpu/automation"
require_relative "../lib/noisemaker_cpu/dsl"
require_relative "../lib/noisemaker_cpu/renderer"

# The fixture's expected values were captured from the pinned upstream tree's
# own automation evaluator (Pipeline.prototype.resolveUniformValue) at the
# recorded sourceRevision; the env-gated test below re-proves them against a
# live tree.
FIXTURE = JSON.parse(
  File.binread(File.expand_path("fixtures/osc-automation-golden.json", __dir__))
).freeze

SPECS = [nil, { "min" => 0, "max" => 1 }, { "min" => -2, "max" => 3 },
         { "type" => "int" }, { "type" => "int", "min" => 1, "max" => 5 }].freeze

BUNDLE_EFFECTS = JSON.parse(
  File.binread(File.expand_path("../lib/noisemaker_cpu/bundle/metadata.json", __dir__))
)["effects"].freeze

def err_str
  yield
  ""
rescue StandardError => e
  e.message
end

class TestDslOscAutomation < Minitest::Test
  def resolve(config, time, spec_index)
    NoisemakerCpu::Automation.resolve_automation_uniform(config, time, SPECS[spec_index])
  end

  def render(source, time: 0.0, width: 8, height: 8)
    NoisemakerCpu::Renderer.render_dsl(source, width: width, height: height, seed: 1, time: time)
  end

  # f32 rounding of the double value (what the renderer applies when a
  # resolved value becomes a kernel uniform).
  def f32(x)
    [x].pack("e").unpack1("e")
  end

  def test_osc_automation_evaluation_matches_the_upstream_oracle_captured_at_the_pinned_revision
    refute_empty FIXTURE["cases"]
    FIXTURE["cases"].each do |entry|
      label = "#{entry['label']} t=#{entry['time']} spec=#{entry['specIndex']}"
      spec = SPECS[entry["specIndex"]]
      actual = resolve(entry["config"], entry["time"], entry["specIndex"])
      expected = entry["expected"]
      next if expected == actual

      # The fixture was captured with V8's fdlibm trigonometry; this port
      # evaluates with the platform libm -- the same native-libm choice every
      # f32 kernel in this port makes (where f32 rounding absorbs it). The
      # renderer consumes a resolved value as an f32 uniform, so the binding
      # contract is f32-identical results with the double drift confined to
      # the last bits (measured: <= 4 ulp across all 1960 captured cases).
      # Integer selectors round the resolved value and are held to exact
      # equality: a last-bit drift may never cross a rounding boundary.
      refute spec && spec["type"] == "int", "#{label}: integer selector must match exactly"
      assert_equal f32(expected), f32(actual), "#{label}: resolved value must be f32-identical"
      tolerance = [expected.abs, actual.abs].max * 2**-50
      assert_operator (actual - expected).abs, :<=, tolerance,
                     "#{label}: drift beyond the platform-libm last-bits allowance"
    end
  end

  def test_every_noise2d_case_from_the_upstream_range_is_covered
    labels = FIXTURE["cases"].select { |entry| entry["config"]["oscType"] == 6 }
                            .map { |entry| entry["label"] }.to_set
    %w[defaults range speed2.5 offset0.3 seed42 fm-speed nested-min negative-speed].each do |suffix|
      assert_includes labels, "kind6-#{suffix}", "missing kind6-#{suffix}"
    end
  end

  # The live check runs the pinned upstream tree's own evaluator over the
  # fixture through node (Pipeline is an ESM module there), then requires this
  # port's evaluator to agree on every case.
  def test_osc_automation_reproves_against_the_live_pinned_upstream_tree_when_available
    reference_root = ENV["NM_REFERENCE_ROOT"]
    skip "NM_REFERENCE_ROOT is not set" unless reference_root
    skip "node is unavailable" unless system("node", "--version", out: File::NULL, err: File::NULL)

    pipeline = File.join(reference_root, "shaders", "src", "runtime", "pipeline.js")
    fixture_path = File.expand_path("fixtures/osc-automation-golden.json", __dir__)
    script = <<~JS
      import { readFile } from 'node:fs/promises'
      import { pathToFileURL } from 'node:url'
      const upstream = await import(pathToFileURL(process.argv[1]).href)
      const resolveUniformValue = upstream.Pipeline.prototype.resolveUniformValue
      const fixture = JSON.parse(await readFile(process.argv[2], 'utf8'))
      const specs = [undefined, { min: 0, max: 1 }, { min: -2, max: 3 },
                     { type: 'int' }, { type: 'int', min: 1, max: 5 }]
      const actuals = fixture.cases.map(({ config, time, specIndex }) =>
        resolveUniformValue.call({ externalState: null },
                                 JSON.parse(JSON.stringify(config)), time,
                                 specs[specIndex] === undefined ? undefined : JSON.parse(JSON.stringify(specs[specIndex]))))
      console.log(JSON.stringify(actuals))
    JS
    out, err, status = Open3.capture3("node", "--input-type=module", "-e", script, pipeline, fixture_path)
    assert status.success?, err
    actuals = JSON.parse(out)
    assert_equal FIXTURE["cases"].length, actuals.length
    FIXTURE["cases"].zip(actuals).each do |entry, actual|
      assert_equal entry["expected"], actual,
                   "live oracle mismatch #{entry['label']} t=#{entry['time']} spec=#{entry['specIndex']}"
    end
  end

  def test_evaluate_automation_keeps_the_0_to_1_oscillator_contract_and_depth_guard
    automation = NoisemakerCpu::Automation
    sine = { "type" => "Oscillator", "oscType" => 0, "min" => 0, "max" => 1, "speed" => 1, "offset" => 0, "seed" => 1 }
    assert_in_delta 0.5, automation.evaluate_automation(sine, 0.25), 1e-12
    assert_equal 0, automation.evaluate_automation(sine, 0)
    assert_in_delta 0.0, automation.evaluate_automation(sine, 1), 1e-12
    assert_equal true, automation.automation_value?(sine)
    assert_equal false, automation.automation_value?({ "type" => "Midi" })
    # Depth > 8 collapses nested fields to the range-scaled zero, as upstream's
    # evaluator does; the top-level oscillator still evaluates deterministically.
    deep = sine
    10.times { deep = { "type" => "Oscillator", "oscType" => 0, "min" => deep, "max" => 1, "speed" => 1, "offset" => 0, "seed" => 1 } }
    deep_value = automation.evaluate_automation(deep, 0.5)
    assert deep_value.is_a?(Numeric) && deep_value.finite? && deep_value >= 0 && deep_value <= 1
  end

  def test_an_osc_parameter_renders_byte_identically_to_its_resolved_numeric_value
    automation = NoisemakerCpu::Automation
    time = 0.25
    animated = render(
      "search synth, filter\nsolid().vignette(brightness: osc(type: sine, min: 0.1, max: 0.4)).write(o0)\nrender(o0)",
      time: time
    )
    spec = NoisemakerCpu::Renderer._automation_param_spec(BUNDLE_EFFECTS.fetch("filter/vignette")["params"].fetch("brightness"))
    expected_value = automation.evaluate_automation(
      { "type" => "Oscillator", "oscType" => 0, "min" => 0.1, "max" => 0.4, "speed" => 1, "offset" => 0, "seed" => 1 },
      time, spec
    )
    numeric = render(
      "search synth, filter\nsolid().vignette(brightness: #{expected_value}).write(o0)\nrender(o0)",
      time: time
    )
    assert_equal numeric.to_rgba8, animated.to_rgba8
  end

  def test_an_osc_value_survives_compile_unchanged_and_animates_across_time
    source = "search synth, filter\nsolid().vignette(brightness: osc(type: tri)).write(o0)\nrender(o0)"
    early = render(source, time: 0.1)
    mid = render(source, time: 0.5)
    refute_equal early.to_rgba8, mid.to_rgba8
  end

  def test_int_choices_params_round_the_resolved_automation_value
    automation = NoisemakerCpu::Automation
    time = 0.25
    # The conditional int selector receives the upstream resolveUniformValue
    # rounding contract: the resolved automation value is scaled into its
    # declared range when it declares one, otherwise unscaled, then rounded.
    # classicNoisedeck/cellNoise's `shape` selector declares no range, so the
    # resolved value is the rounded 0..1 output directly.
    shape_spec = BUNDLE_EFFECTS.fetch("classicNoisedeck/cellNoise")["params"].fetch("shape")
    assert_equal({ "type" => "int" }, NoisemakerCpu::Renderer._automation_param_spec(shape_spec))
    result = render(
      "search classicNoisedeck\ncellNoise(shape: osc(type: sine)).write(o0)\nrender(o0)", time: time
    )
    raw = automation.evaluate_automation(
      { "type" => "Oscillator", "oscType" => 0, "min" => 0, "max" => 1, "speed" => 1, "offset" => 0, "seed" => 1 }, time
    )
    numeric = render(
      "search classicNoisedeck\ncellNoise(shape: #{automation.js_round(raw)}).write(o0)\nrender(o0)", time: time
    )
    assert_equal numeric.to_rgba8, result.to_rgba8
    # And the rounded selection is observable: shape 0 and shape 1 differ.
    refute_equal(
      render("search classicNoisedeck\ncellNoise(shape: 0).write(o0)\nrender(o0)", time: time).to_rgba8,
      render("search classicNoisedeck\ncellNoise(shape: 1).write(o0)\nrender(o0)", time: time).to_rgba8
    )
  end

  def test_osc_compile_errors_and_fallbacks_mirror_the_upstream_contract
    pixels = ->(source) { render(source, width: 1, height: 1).to_rgba8 }
    # An osc() whose first positional is not an oscKind member is not an
    # oscillator upstream: the parameter takes its default.
    default_pixels = pixels.call("search synth, filter\nsolid().vignette().write(o0)\nrender(o0)")
    assert_equal default_pixels, pixels.call(
      "search synth, filter\nsolid().vignette(brightness: osc(wobble)).write(o0)\nrender(o0)"
    )
    assert_equal default_pixels, pixels.call(
      "search synth, filter\nsolid().vignette(brightness: osc(7)).write(o0)\nrender(o0)"
    )
    assert_match(/unknown parameter 'phase'/, err_str {
      render("search synth, filter\nsolid().vignette(brightness: osc(type: sine, phase: 1)).write(o0)\nrender(o0)",
             width: 1, height: 1)
    })
    assert_match(/min must be a number/, err_str {
      render("search synth, filter\nsolid().vignette(brightness: osc(type: sine, min: [1, 2])).write(o0)\nrender(o0)",
             width: 1, height: 1)
    })
    # A color parameter takes its declared default through the same fallback
    # (upstream normalizeValue's color branch sees the fallback value, not the call).
    assert_equal pixels.call("search synth\nsolid().write(o0)\nrender(o0)"),
                 pixels.call("search synth\nsolid(color: osc(sine)).write(o0)\nrender(o0)")
  end

  def test_osc_nesting_beyond_the_upstream_depth_limit_is_rejected_at_compile_time
    nested = "osc(type: sine)"
    9.times { nested = "osc(type: sine, min: #{nested})" }
    assert_match(
      /Automation nesting exceeds the maximum depth of 8/,
      err_str {
        render("search synth, filter\nsolid().vignette(brightness: #{nested}).write(o0)\nrender(o0)")
      }
    )
  end

  def test_a_binding_can_hold_an_osc_value_for_reuse_across_steps
    automation = NoisemakerCpu::Automation
    time = 0.25
    bound = render(
      "search synth, filter\nlet wobble = osc(type: sine, min: 0.1, max: 0.4)\n" \
      "solid().vignette(brightness: wobble).write(o0)\nrender(o0)",
      time: time
    )
    spec = NoisemakerCpu::Renderer._automation_param_spec(BUNDLE_EFFECTS.fetch("filter/vignette")["params"].fetch("brightness"))
    expected_value = automation.evaluate_automation(
      { "type" => "Oscillator", "oscType" => 0, "min" => 0.1, "max" => 0.4, "speed" => 1, "offset" => 0, "seed" => 1 },
      time, spec
    )
    numeric = render(
      "search synth, filter\nsolid().vignette(brightness: #{expected_value}).write(o0)\nrender(o0)",
      time: time
    )
    assert_equal numeric.to_rgba8, bound.to_rgba8
  end

  # Iterated effects re-resolve automation per iteration against the
  # iteration's own rewound time (refreshIterationParams). A time-invariant
  # osc value (speed 0) must render byte-identically to the equivalent
  # numeric parameter across the whole iteration loop; a time-varying one
  # must animate the iterated output.
  def test_an_osc_parameter_renders_byte_identically_across_an_iterated_effect
    time = 0.25
    animated = render(
      "search filter, synth\nsolid().motionBlur(amount: osc(type: sine, min: 0.5, max: 0.5, speed: 0))" \
      ".write(o0)\nrender(o0)", time: time
    )
    numeric = render(
      "search filter, synth\nsolid().motionBlur(amount: 50).write(o0)\nrender(o0)", time: time
    )
    assert_equal numeric.to_rgba8, animated.to_rgba8
  end

  def test_an_osc_parameter_animates_an_iterated_effect
    source = "search filter, synth\n" \
             "solid().motionBlur(amount: osc(type: saw, min: 0, max: 1), iterationCount: 3).write(o0)\nrender(o0)"
    early = render(source, time: 0.1)
    mid = render(source, time: 0.5)
    refute_equal early.to_rgba8, mid.to_rgba8
  end
end


class TestUnsupportedRealtimeInput < Minitest::Test
  ["midi(channel: 1, min: 0.8)", "audio(band: audioBand.low, min: 0.8)"].each_with_index do |call, index|
    [false, true].each do |binding|
      define_method("test_unsupported_input_#{index}_binding_#{binding}") do
        prefix = binding ? "let input = #{call}\n" : ""
        value = binding ? "input" : call
        result = nil
        out, err = capture_io do
          result = NoisemakerCpu::Renderer.render_dsl("search synth\n#{prefix}noise(seed: 1, scaleX: #{value}).write(o0)\nrender(o0)", width: 8, height: 8, seed: 1, time: 0.25)
        end
        assert_empty out
        assert_match(/Warning: (midi|audio)\(\) is unsupported in CPU ports; real-time input is unavailable/, err)
        baseline = NoisemakerCpu::Renderer.render_dsl("search synth\nnoise(seed: 1).write(o0)\nrender(o0)", width: 8, height: 8, seed: 1, time: 0.25)
        assert_equal baseline.to_rgba8, result.to_rgba8
      end
    end
  end

  def compile_program(body, header = "search synth, filter, mixer")
    NoisemakerCpu::DSL.compile_dsl("#{header}\n#{body}\nrender(o0)", BUNDLE_EFFECTS)
  end

  def test_osc_resolves_osc_type_enum_paths_directly_and_via_let_and_drops_excess_positionals
    expected_types = [["sine", 0], ["linear", 1], ["sawtooth", 2], ["sawtoothInv", 3],
                      ["square", 4], ["noise1d", 5], ["noise2d", 6]]
    expected_types.each do |name, kind|
      direct = compile_program("noise(scaleX: osc(type: oscType.#{name}, min: 0.2, max: 0.8)).write(o0)", "search synth")
      assert_equal kind, direct["chains"][0]["steps"][0]["params"]["scaleX"]["oscType"], "direct oscType.#{name}"
      assert_empty direct["diagnostics"], "direct oscType.#{name} diagnostics"

      via_let = compile_program("let k = oscType.#{name}\nnoise(scaleX: osc(type: k)).write(o0)", "search synth")
      assert_equal kind, via_let["chains"][0]["steps"][0]["params"]["scaleX"]["oscType"], "let oscType.#{name}"
      assert_empty via_let["diagnostics"], "let oscType.#{name} diagnostics"

      chained = compile_program("let k1 = oscType.#{name}\nlet k2 = k1\nnoise(scaleX: osc(type: k2)).write(o0)", "search synth")
      assert_equal kind, chained["chains"][0]["steps"][0]["params"]["scaleX"]["oscType"], "chained let oscType.#{name}"
      assert_empty chained["diagnostics"], "chained let oscType.#{name} diagnostics"
    end

    # An unknown oscType member and a bare oscType-only name fall back to oscType 0 with S002.
    [["oscType.bogus", "oscType.bogus"], ["linear", "linear"]].each do |type, label|
      fallback = compile_program("noise(scaleX: osc(type: #{type})).write(o0)", "search synth")
      assert_equal 0, fallback["chains"][0]["steps"][0]["params"]["scaleX"]["oscType"], type
      assert_equal(
        [{ "code" => "S002", "severity" => "warning",
           "message" => "osc() type must resolve to a supported enum value: '#{label}'" }],
        fallback["diagnostics"], type
      )
    end

    # Excess positional arguments on an oscillator are dropped; a bare first
    # positional is not an oscillator, so the parameter takes its default with S002.
    fallback = compile_program("noise(scaleX: osc(sine, 0, 1, 1, 0, 1, 999)).write(o0)", "search synth")
    assert_equal 75, fallback["chains"][0]["steps"][0]["params"]["scaleX"]
    assert_equal(
      [{ "code" => "S002", "severity" => "warning",
         "message" => "Argument out of range for 'scaleX' in noise()" }],
      fallback["diagnostics"]
    )

    dropped = compile_program("noise(scaleX: osc(sine, 0, 1, 1, 0, 1, speed: 2)).write(o0)", "search synth")
    dropped_value = dropped["chains"][0]["steps"][0]["params"]["scaleX"]
    assert_equal 2, dropped_value["speed"]
    assert_equal 1, dropped_value["offset"]
    assert_equal 0, dropped_value["seed"]
    assert_empty dropped["diagnostics"]

    exact_mixed = compile_program("noise(scaleX: osc(type: oscType.linear, 0.2, 0.8, 2, 0.1, 7)).write(o0)", "search synth")
    exact_value = exact_mixed["chains"][0]["steps"][0]["params"]["scaleX"]
    assert_equal 1, exact_value["oscType"]
    assert_equal 7, exact_value["seed"]
    assert_empty exact_mixed["diagnostics"]
  end

  def test_osc_follows_the_authority_for_excess_positionals_calls_that_are_not_oscillators_and_unresolved_types
    step_for = lambda do |program, func|
      program["chains"].flat_map { |chain| chain["steps"] }
                       .find { |entry| entry["effect_id"]&.end_with?("/#{func}") }
    end
    param = lambda do |program, func, name|
      step_for.call(program, func)["params"][name]
    end
    spec_default = lambda do |program, func, name|
      spec = BUNDLE_EFFECTS.fetch(step_for.call(program, func).fetch("effect_id"))
      spec["params"][name]["default"]
    end
    oscillator = ->(value) { value.slice("type", "oscType", "min", "max", "speed", "offset", "seed") }
    osc = lambda do |fields = {}|
      { "type" => "Oscillator", "oscType" => 0, "min" => 0, "max" => 1, "speed" => 1, "offset" => 0, "seed" => 1 }.merge(fields)
    end
    out_of_range = ->(name, func) do
      { "code" => "S002", "severity" => "warning", "message" => "Argument out of range for '#{name}' in #{func}()" }
    end
    unresolved_type = lambda do |label|
      message = label ? "osc() type must resolve to a supported enum value: '#{label}'" :
                        "osc() type must resolve to a supported enum value"
      { "code" => "S002", "severity" => "warning", "message" => message }
    end

    # The authority's parser fills the six slots and drops every further positional, with no diagnostic.
    [["osc(oscKind.sine, 0, 1, 1, 0, 1, 999)", {}],
     ["osc(oscKind.sine, 0, 1, 1, 0, 1, 999, 5)", {}],
     ["osc(oscKind.sine, 0, 1, 1, 0, 1, unknownVar)", {}],
     ["osc(type: oscKind.sine, 0, 1, 1, 0, 1, 999)", {}],
     ["osc(type: oscType.linear, 0, 1, 1, 0, 1, 7)", { "oscType" => 1 }],
     ["osc(oscKind.tri, 0.2, 0.8, 2, 0.1, 3, 99)", { "oscType" => 1, "min" => 0.2, "max" => 0.8, "speed" => 2, "offset" => 0.1, "seed" => 3 }],
     ["osc(sine, 0, 1, 1, 0, 1, speed: 2)", { "speed" => 2, "offset" => 1, "seed" => 0 }]].each do |call, fields|
      program = compile_program("noise(scaleX: #{call}).write(o0)")
      assert_equal osc.call(fields), oscillator.call(param.call(program, "noise", "scaleX")), call
      assert_empty program["diagnostics"], call
    end

    # An osc() call with no type keyword, no oscKind member first, and keywords other
    # than the oscillator's own is not an oscillator: the parameter takes its default with S002.
    ["noise(scaleX: osc(sine, 0, 1, 1, 0, 1, 999)).write(o0)",
     "noise(scaleX: osc(sine, 0, 1, 1, 0, 1)).write(o0)",
     "noise(scaleX: osc(oscType.linear, 2, 8)).write(o0)",
     "noise(scaleX: osc(tri)).write(o0)",
     "noise(scaleX: osc(1, 0, 1)).write(o0)",
     "noise(scaleX: osc(sine, foo: 1)).write(o0)",
     "noise(scaleX: osc(sine, unknownVar)).write(o0)",
     "let k = oscKind.sine\nnoise(scaleX: osc(k, 0, 1)).write(o0)",
     "let o = osc(sine, 0, 1)\nnoise(scaleX: o).write(o0)"].each do |body|
      program = compile_program(body)
      assert_equal spec_default.call(program, "noise", "scaleX"), param.call(program, "noise", "scaleX"), body
      assert_equal [out_of_range.call("scaleX", "noise")], program["diagnostics"], body
    end

    [["noise(octaves: osc(sine, 0, 1)).write(o0)", "noise", "octaves"],
     ["noise(seed: osc(sine, 0, 1)).write(o0)", "noise", "seed"],
     ["noise(wrap: osc(sine)).write(o0)", "noise", "wrap"],
     ["noise(colorMode: osc(sine)).write(o0)", "noise", "colorMode"],
     ["solid(color: osc(sine)).write(o0)", "solid", "color"],
     ["noise().tint(color: osc(sine)).write(o0)", "tint", "color"],
     ["media(imageSize: osc(sine)).write(o0)", "media", "imageSize"]].each do |body, func, name|
      program = compile_program(body)
      assert_equal spec_default.call(program, func, name), param.call(program, func, name), body
      assert_equal [out_of_range.call(name, func)], program["diagnostics"], body
    end

    # Member parameters fall back to their declared default without S002; string parameters reject with S001.
    palette_fallback = compile_program("noise().palette(index: osc(sine)).write(o0)")
    assert_equal spec_default.call(palette_fallback, "palette", "index"), param.call(palette_fallback, "palette", "index")
    assert_empty palette_fallback["diagnostics"]
    error = assert_raises(NoisemakerCpu::DSL::Error) { compile_program("noise().text(text: osc(sine)).write(o0)") }
    assert_equal "S001", error.code
    assert_includes error.message, "String parameter 'text' requires a quoted string literal, got Call"

    # Diagnostics follow parameter definition order regardless of argument write order.
    ordered_a = compile_program("noise(scaleX: osc(sine, 0, 1), octaves: osc(sine)).write(o0)")
    ordered_b = compile_program("noise(octaves: osc(sine), scaleX: osc(sine, 0, 1)).write(o0)")
    assert_equal [out_of_range.call("octaves", "noise"), out_of_range.call("scaleX", "noise")], ordered_a["diagnostics"]
    assert_equal [out_of_range.call("octaves", "noise"), out_of_range.call("scaleX", "noise")], ordered_b["diagnostics"]

    [["osc(sine, min: 0.2)", { "min" => 0.2 }], ["osc(min: 0.2)", { "min" => 0.2 }], ["osc()", {}]].each do |call, fields|
      program = compile_program("noise(scaleX: #{call}).write(o0)")
      assert_equal osc.call(fields), oscillator.call(param.call(program, "noise", "scaleX")), call
      assert_empty program["diagnostics"], call
    end

    # A type that names no kind from 0 to 6 falls back to 0 with S002.
    [["oscType.nope", "oscType.nope"],
     ["oscKind.nope", "oscKind.nope"],
     ["foo.bar", "foo.bar"],
     ["oscKind.sine.x", "oscKind.sine.x"],
     ["zzz", "zzz"],
     ["linear", "linear"],
     ["9", "9"],
     ["2.5", "2.5"],
     ["-1", "-1"],
     ["true", "true"],
     ["false", "[Boolean]"],
     ["midiMode.polyPressure", "midiMode.polyPressure"],
     ["1 + 9", "10"],
     ["[1, 2]", "[ArrayLiteral]"],
     ["vec3(1, 2, 3)", "vec3"],
     ["#ff0000", "1,0,0,1"],
     ["osc(type: sine)", "[Oscillator]"],
     ["osc(sine)", nil]].each do |type, label|
      program = compile_program("noise(scaleX: osc(type: #{type})).write(o0)")
      assert_equal osc.call, oscillator.call(param.call(program, "noise", "scaleX")), type
      assert_equal [unresolved_type.call(label)], program["diagnostics"], type
    end

    let_osc_type = compile_program("let o = osc(type: sine)\nnoise(scaleX: osc(type: o)).write(o0)")
    assert_equal osc.call, oscillator.call(param.call(let_osc_type, "noise", "scaleX"))
    assert_equal [unresolved_type.call("[Oscillator]")], let_osc_type["diagnostics"]

    positional_nope = compile_program("noise(scaleX: osc(oscKind.nope, 0, 1)).write(o0)")
    assert_equal osc.call, oscillator.call(param.call(positional_nope, "noise", "scaleX"))
    assert_equal [unresolved_type.call("oscKind.nope")], positional_nope["diagnostics"]

    [["synth.noise.colorMode.rgb", 1],
     ["palette.fiveG", 2],
     ["tri", 1],
     ["sine", 0],
     ["0", 0]].each do |type, osc_type|
      program = compile_program("noise(scaleX: osc(type: #{type})).write(o0)")
      assert_equal osc.call("oscType" => osc_type), oscillator.call(param.call(program, "noise", "scaleX")), type
      assert_empty program["diagnostics"], type
    end

    [["noise(scaleX: osc(type: \"sine\")).write(o0)", "String literal not allowed for osc() type: 'sine'"],
     ["let s = \"sine\"\nnoise(scaleX: osc(type: s)).write(o0)", "String literal not allowed for osc() type: 'sine'"],
     ["noise(scaleX: osc(type: \"\")).write(o0)", "String literal not allowed for osc() type: '[String]'"],
     ["noise(scaleX: osc(type: \"type\")).write(o0)", "String literal not allowed for osc() type\n"],
     ["noise(scaleX: osc(oscKind.sine, foo: 1)).write(o0)", "unknown parameter 'foo'"]].each do |body, message|
      error = assert_raises(NoisemakerCpu::DSL::Error) { compile_program(body) }
      assert_includes error.message, message
    end
  end
end
