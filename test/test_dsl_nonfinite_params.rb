# frozen_string_literal: true

# Mirror of the CPU port's non-finite parameter validation coverage
# (noisemaker-for-cpu test/dsl-nonfinite-params.test.js), adapted to Ruby /
# minitest. Upstream's validator passes a non-finite Number argument (or a
# JSON-cloned let-bound one: null for the infinities and NaN, 0 for -0)
# through bool (value !== 0) and member/palette validation; the direct API
# keeps rejecting them. Runtime rendering tolerates the passed-through
# values exactly as the oracle kernels do.

require "minitest/autorun"
require_relative "../lib/noisemaker_cpu/dsl"
require_relative "../lib/noisemaker_cpu/renderer"

# GAP-097. The pinned reference compiler (noisemaker, as recorded in the issue
# 74 evidence: REF ridges=true / channel=Infinity / channel=null / index=Infinity
# lines) evaluates a bool parameter from a Number argument with `value !== 0`,
# passes a direct non-finite Number through member/palette validation, and
# resolves a `let`-bound non-finite Number to its JSON-serialized form (null,
# with -0 becoming 0). The port matched float/int handling this way and must
# not raise DslError on these arguments either.

D = NoisemakerCpu::DSL

class TestDslNonfiniteParams < Minitest::Test
  NON_FINITE = { "1 / 0" => Float::INFINITY, "-1 / 0" => -Float::INFINITY, "0 / 0" => Float::NAN }.freeze

  CASES = [
    { label: "noise(ridges: V)", template: "search synth\nnoise(ridges: V).write(o0)\nrender(o0)",
      port_id: "synth/noise", param: "ridges", type: "bool" },
    { label: "curl(ridges: V)", template: "search synth, filter\ncurl(ridges: V).write(o0)\nrender(o0)",
      port_id: "synth/curl", param: "ridges", type: "bool" },
    { label: "channel(channel: V)", template: "search synth, filter\nnoise().channel(channel: V).write(o0)\nrender(o0)",
      port_id: "filter/channel", param: "channel", type: "member" },
    { label: "osc2d(oscType: V)", template: "search synth\nosc2d(oscType: V).write(o0)\nrender(o0)",
      port_id: "synth/osc2d", param: "oscType", type: "member" },
    { label: "palette(index: V)", template: "search synth, filter\nnoise().palette(index: V).write(o0)\nrender(o0)",
      port_id: "filter/palette", param: "index", type: "palette" },
    { label: "palette3d(index: V)",
      template: "search synth3d, filter3d, render\nnoise3d(seed: 1).palette3d(index: V).render3d().write(o0)\nrender(o0)",
      port_id: "filter3d/palette3d", param: "index", type: "member" },
  ].freeze

  def case_programs(bound:, value:)
    CASES.map do |entry|
      source = if bound
                 "search #{entry[:template].lines.first.sub('search ', '').strip}\nlet x = #{value}\n" +
                   entry[:template].lines[1..].join.sub("V", "x")
               else
                 entry[:template].sub("V", value)
               end
      entry.merge(bound: bound, value: value, source: source)
    end
  end

  def all_programs
    programs = NON_FINITE.keys.flat_map { |value| [false, true].flat_map { |bound| case_programs(bound: bound, value: value) } }
    # The palette3d programs (noise3d + render3d volume renders) dominate the
    # runtime render cost by far; leading with them spreads one heavy render
    # into each file shard's `i % total` slice instead of stacking several
    # into the slices that the deterministic order produces.
    heavy, light = programs.partition { |entry| entry[:port_id] == "filter3d/palette3d" }
    heavy + light
  end

  def port_param(source, port_id, param)
    plan = D.compile_dsl(source, NoisemakerCpu::Renderer.meta["effects"])
    plan["chains"].each do |chain|
      chain["steps"].each do |step|
        return step["params"][param] if step["kind"] == "effect" && step["effect_id"] == port_id &&
                                        step["params"].key?(param)
      end
    end
    nil
  end

  def render_dsl(source)
    NoisemakerCpu::Renderer.render_dsl(source, width: 8, height: 8, seed: 1, time: 0.25)
  end

  def test_bool_parameters_coerce_non_finite_arguments_with_value_ne_zero
    # Direct non-finite literals and let-bound clones coerce with `value != 0`
    # (upstream's `value !== 0`): both render exactly as the true literal.
    truthy = render_dsl("search synth\nnoise(ridges: 2).write(o0)\nrender(o0)").to_rgba8
    falsy = render_dsl("search synth\nnoise(ridges: 0).write(o0)\nrender(o0)").to_rgba8
    refute_equal truthy, falsy
    ["1 / 0", "0 / 0"].each do |value|
      [false, true].each do |bound|
        rendered = render_dsl(case_programs(bound: bound, value: value).first[:source]).to_rgba8
        assert_equal truthy, rendered, "ridges: #{value} (bound: #{bound})"
      end
    end
  end

  def test_member_parameters_pass_non_finite_numbers_through_and_json_clone_let_bound_ones
    NON_FINITE.each do |literal, expected|
      CASES.select { |entry| entry[:type] == "member" }.each do |entry|
        direct = port_param(entry[:template].sub("V", literal), entry[:port_id], entry[:param])
        assert_same_kind expected, direct, "#{entry[:label]}: #{literal}"
        bound = case_programs(bound: true, value: literal).find { |item| item[:port_id] == entry[:port_id] }
        assert_nil port_param(bound[:source], entry[:port_id], entry[:param]),
                   "#{entry[:label]}: let x = #{literal}"
      end
    end
    bound_zero = port_param(case_programs(bound: true, value: "-0").find { |item| item[:port_id] == "filter/channel" }[:source],
                            "filter/channel", "channel")
    assert_equal 0, bound_zero
    assert_instance_of Integer, bound_zero
  end

  def test_palette_parameters_pass_non_finite_numbers_through_and_json_clone_let_bound_ones
    NON_FINITE.each do |literal, expected|
      CASES.select { |entry| entry[:type] == "palette" }.each do |entry|
        direct = port_param(entry[:template].sub("V", literal), entry[:port_id], entry[:param])
        assert_same_kind expected, direct, "#{entry[:label]}: #{literal}"
        bound = case_programs(bound: true, value: literal).find { |item| item[:port_id] == entry[:port_id] }
        assert_nil port_param(bound[:source], entry[:port_id], entry[:param]),
                   "#{entry[:label]}: let x = #{literal}"
      end
    end
    bound_zero = port_param(case_programs(bound: true, value: "-0").find { |item| item[:port_id] == "filter/palette" }[:source],
                            "filter/palette", "index")
    assert_equal 0, bound_zero
    assert_instance_of Integer, bound_zero
  end

  def assert_same_kind(expected, actual, message)
    assert_equal expected.to_s, actual.to_s, message
    if expected.nan?
      assert_predicate actual, :nan?
    else
      assert_predicate actual, :infinite?
    end
  end

  def test_compiling_non_finite_boolean_and_member_arguments_emits_no_diagnostics
    require "stringio"
    original = $stderr
    $stderr = StringIO.new
    begin
      all_programs.each { |entry| D.compile_dsl(entry[:source], NoisemakerCpu::Renderer.meta["effects"]) }
      assert_empty $stderr.string.lines.map(&:strip).reject(&:empty?)
    ensure
      $stderr = original
    end
  end

  def test_the_direct_api_still_rejects_non_finite_member_arguments_and_numeric_booleans
    error = assert_raises(ArgumentError) do
      NoisemakerCpu::Renderer.render_effect("filter/channel", { "channel" => Float::INFINITY },
                                           width: 3, height: 2)
    end
    assert_includes error.message, "filter/channel"
    assert_includes error.message, "expected an integer or one of"

    error = assert_raises(ArgumentError) do
      NoisemakerCpu::Renderer.render_effect("synth/noise", { "seed" => 1, "ridges" => 2 }, width: 3, height: 2)
    end
    assert_includes error.message, "synth/noise"
    assert_includes error.message, "expected true/false, 1/0, yes/no or on/off"

    error = assert_raises(ArgumentError) do
      NoisemakerCpu::Renderer.render_effect("synth/noise", { "seed" => 1, "ridges" => Float::INFINITY },
                                           width: 3, height: 2)
    end
    assert_includes error.message, "expected true/false, 1/0, yes/no or on/off"
  end

  def test_let_bound_non_finite_arguments_on_numeric_types_still_fail_validation
    # The oracle validator rejects the JSON-cloned null on float and int
    # parameters instead of substituting the default; only bool and
    # member/palette arguments pass it through.
    ["search synth\nlet x = 1 / 0\nnoise(scaleX: x).write(o0)\nrender(o0)",
     "search synth\nlet x = 1 / 0\nosc2d(freq: x).write(o0)\nrender(o0)",
     "search synth\nnoise(scaleX: 1 / 0).write(o0)\nrender(o0)"].each do |source|
      error = assert_raises(ArgumentError) { render_dsl(source) }
      assert_includes error.message, "expected", source
    end
  end

  def test_runtime_rendering_handles_non_finite_and_null_member_and_palette_values
    programs = all_programs
    if (shard = ENV["NOISEMAKER_TEST_FILE_SHARD"])
      index, total = shard.split("/").map(&:to_i)
      programs = programs.each_with_index.select { |_entry, i| i % total == index }.map(&:first)
    end
    programs.each do |entry|
      source = entry[:source]
      if source.include?("3d")
        source = source.sub("noise3d(seed: 1)", "noise3d(seed: 1, volumeSize: x16)")
                       .sub("palette3d(", "palette3d(volumeSize: x16, ")
                       .sub("render3d()", "render3d(volumeSize: v16)")
      end
      result = render_dsl(source)
      assert_equal 8, result.width, source
      assert_predicate result.data.select { |value| value.is_a?(Float) && !value.finite? }, :empty?, source
    end
  end
end
