# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/noisemaker_cpu"
require_relative "../lib/noisemaker_cpu/dsl"
require_relative "../lib/noisemaker_cpu/parameters"
require_relative "../lib/noisemaker_cpu/automation"
require_relative "../lib/noisemaker_cpu/uint_math"
require_relative "../lib/noisemaker_cpu/renderer"
require_relative "../lib/noisemaker_cpu/iteration"
require_relative "../lib/noisemaker_cpu/transpiler/preprocess"

class TestContracts2x < Minitest::Test
  UM = NoisemakerCpu::UintMath
  P = NoisemakerCpu::Parameters
  D = NoisemakerCpu::DSL
  R = NoisemakerCpu::Renderer
  PP = NoisemakerCpu::Transpiler::Preprocess

  # ---- Integer hash library & fail-closed GLSL #include ----

  def test_integer_hash_matches_tracked_vectors_bit_for_bit
    [
      [0, 129_708_002, 0.030199944972991943],
      [1, 2_831_084_092, 0.6591631174087524],
      [42, 1_223_963_391, 0.28497612476348877],
      [1337, 3_761_346_165, 0.8757566213607788],
      [2_147_483_647, 3_919_530_446, 0.9125867486000061],
      [2_147_483_648, 566_699_590, 0.13194501399993896],
      [3_735_928_559, 1_730_779_506, 0.40297847986221313],
      [4_294_967_295, 3_861_530_882, 0.8990827202796936],
    ].each do |input, expected, unorm|
      out = UM.hash_u32(input)
      assert_equal expected, out, "hash_u32(#{input})"
      assert_equal unorm, UM.hash_to_unorm(out), "hash_to_unorm(#{out})"
    end

    [
      [[0, 0], 817_759_070],
      [[1, 2], 2_112_726_488],
      [[42, 99], 2_495_159_676],
      [[4_294_967_295, 2_147_483_648], 2_323_923_399],
      [[123_456, 789_012], 731_245_721],
    ].each do |vec, expected|
      assert_equal expected, UM.hash_uvec2(vec), "hash_uvec2(#{vec.inspect})"
    end

    [
      [[0, 0, 0], 2_145_236_065],
      [[1, 2, 3], 1_493_219_802],
      [[17, 31, 63], 3_736_070_669],
      [[4_294_967_295, 305_419_896, 2_596_069_104], 2_744_203_245],
    ].each do |vec, expected|
      assert_equal expected, UM.hash_uvec3(vec), "hash_uvec3(#{vec.inspect})"
    end

    [
      [[0, 0, 0, 0], 2_368_882_721],
      [[1, 2, 3, 4], 4_257_183_816],
      [[10, 20, 30, 40], 2_443_925_079],
      [[4_294_967_295, 0, 2_147_483_648, 1], 604_163_281],
    ].each do |vec, expected|
      assert_equal expected, UM.hash_uvec4(vec), "hash_uvec4(#{vec.inspect})"
    end

    [
      [[0, 0, 0], [2_611_992_518, 2_833_812_075, 1_058_359_340]],
      [[1, 2, 3], [4_204_755_366, 1_223_881_804, 1_500_469_937]],
      [[7, 19, 41], [2_746_097_713, 466_482_052, 1_646_601_669]],
      [[4_294_967_295, 2_147_483_648, 2_147_483_647], [1_742_533_250, 1_239_973_399, 268_536_087]],
    ].each do |vec, expected|
      assert_equal expected, UM.pcg3d(vec), "pcg3d(#{vec.inspect})"
    end

    [
      [[0, 0], 0, 2_145_236_065],
      [[-1, -1], 1, 1_372_802_765],
      [[-123, 456], 42, 944_083_597],
      [[1024, -2048], 3_735_928_559, 3_714_232_730],
    ].each do |cell, seed, expected|
      assert_equal expected, UM.cell_hash2(cell, seed)
    end

    [
      [[0, 0, 0], 0, 2_368_882_721],
      [[-1, -2, -3], 7, 2_712_296_320],
      [[15, -31, 63], 99, 1_736_753_617],
    ].each do |cell, seed, expected|
      assert_equal expected, UM.cell_hash3(cell, seed)
    end

    [
      [-2_147_483_648, 2_147_483_648],
      [-42, 4_294_967_254],
      [-1, 4_294_967_295],
      [0, 0],
      [1, 1],
      [12_345, 12_345],
    ].each do |inp, expected|
      assert_equal expected, UM.seed_u32(inp)
    end

    [
      [0, 0, 817_759_070, 0.19039934873580933, 1_044_576_268],
      [1, 0, 1_583_546_800, 0.3686981797218323, 1_052_558_850],
      [42, 7, 2_386_313_513, 0.5556069016456604, 1_057_897_537],
      [4_294_967_295, 1337, 1_924_706_804, 0.44813066720962524, 1_055_224_162],
    ].each do |seed, idx, expected_u, expected_f, expected_bits|
      assert_equal expected_u, UM.rand_u32(seed, idx)
      f = UM.rand_f32(seed, idx)
      assert_equal expected_f, f
      assert_equal expected_bits, UM.float_bits_to_uint(f)
    end

    [
      [-2.1, -3, 4_294_967_293],
      [-1.0, -1, 4_294_967_295],
      [-0.01, -1, 4_294_967_295],
      [0.0, 0, 0],
      [3.75, 3, 3],
    ].each do |inp, expected_i, expected_u|
      assert_equal expected_i, UM.lattice_i32(inp)
      assert_equal expected_u, UM.u32(UM.lattice_i32(inp))
    end

    [
      [[0.0, 0.0], [0, 0], 7, 3_767_225_587],
      [[-0.25, 1.75], [-1, 1], 7, 2_803_433_137],
      [[-3.99, -0.01], [-4, -1], 7, 3_620_266_538],
      [[12.5, 0.5], [12, 0], 7, 2_006_847_133],
    ].each do |coord, cell, seed, expected|
      assert_equal cell, UM.lattice_ivec2(coord)
      assert_equal expected, UM.cell_hash2(UM.lattice_ivec2(coord), seed)
    end

    [
      [[-1.25, 0.5, -0.01], [-2, 0, -1], 99, 1_468_301_898],
      [[3.75, -2.0, 4.99], [3, -2, 4], 99, 2_497_827_351],
      [[0.0, -0.5, 100.25], [0, -1, 100], 99, 747_315_264],
    ].each do |coord, cell, seed, expected|
      assert_equal cell, UM.lattice_ivec3(coord)
      assert_equal expected, UM.cell_hash3(UM.lattice_ivec3(coord), seed)
    end
  end

  def test_glsl_include_preprocessor_expands_and_fails_closed
    src = <<~GLSL
      #version 300 es
      precision highp float;
      // #include "shared/missing_in_line_comment.glsl"
      /* #include "shared/missing_in_block_comment.glsl" */
      #include "shared/hash.glsl"
      #include "shared/hash.glsl"
      out vec4 fragColor;
      void main() {
          uint h = nm_hash_u32(42u);
          fragColor = vec4(nm_hash_to_unorm(h), 0.0, 0.0, 1.0);
      }
    GLSL

    norm = PP.normalize(src)
    assert_includes norm["source"], "uint nm_hash_u32(uint u)"
    assert_equal 1, norm["source"].scan("uint nm_hash_u32(uint u)").length, "duplicate #include must deduplicate"
    refute_includes norm["source"], '#include "shared/hash.glsl"'

    # Missing target fails closed.
    assert_raises(ArgumentError) do
      PP.normalize("#include \"shared/nonexistent.glsl\"\nvoid main() {}\n")
    end

    # Path traversal and non-shared prefix fail closed.
    assert_raises(ArgumentError) do
      PP.normalize("#include \"../shared/hash.glsl\"\nvoid main() {}\n")
    end
    assert_raises(ArgumentError) do
      PP.normalize("#include \"other/hash.glsl\"\nvoid main() {}\n")
    end
    assert_raises(ArgumentError) do
      PP.normalize("#include <shared/hash.glsl>\nvoid main() {}\n")
    end
    assert_raises(ArgumentError) do
      PP.normalize("#include \"shared/hash.glsl\" extra\nvoid main() {}\n")
    end

    # Cyclic include fails closed.
    cyclic = {
      "shared/a.glsl" => "#include \"shared/b.glsl\"\n",
      "shared/b.glsl" => "#include \"shared/a.glsl\"\n",
    }
    assert_raises(ArgumentError) do
      PP.normalize("#include \"shared/a.glsl\"\nvoid main() {}\n", {}, includes: cyclic)
    end
  end

  # ---- Discrete integer rounding, 2^24 refusal, round-before-clamp ----

  def test_discrete_int_rounding_bounds_and_round_before_clamp
    assert_equal 0, P.js_round(0.49999999999999994)
    assert_equal 1, P.js_round(0.5)
    assert_equal 0, P.js_round(-0.5)
    assert_equal(-1, P.js_round(-0.5000000000000001))
    assert_equal 3, P.js_round(2.5)
    assert_equal(-2, P.js_round(-2.5))
    assert_equal 4_503_599_627_370_496, P.js_round(4_503_599_627_370_495.5)

    # Round BEFORE clamp.
    assert_equal 8, P.coerce_discrete_int(8.4, min: 1, max: 8, clamp: true)
    assert_equal 8, P.coerce_discrete_int(8.5, min: 1, max: 8, clamp: true)
    assert_equal(-2, P.coerce_discrete_int(-2.5, min: -10, max: 10, clamp: true))
    assert_equal 3, P.coerce_discrete_int(2.5, min: -10, max: 10, clamp: true)
    assert_equal 0, P.coerce_discrete_int(-0.5, min: -10, max: 10, clamp: true)

    # Boundary acceptance at |round(x)| < 2^24.
    assert_equal 16_777_215, P.coerce_discrete_int(16_777_215)
    assert_equal(-16_777_215, P.coerce_discrete_int(-16_777_215))
    assert_equal(-16_777_215, P.coerce_discrete_int(-16_777_215.5))

    # Refusal at |round(x)| >= 2^24 and non-finite.
    [Float::NAN, Float::INFINITY, -Float::INFINITY, 16_777_216, -16_777_216, 16_777_215.5, -16_777_216.5].each do |bad|
      assert_raises(ArgumentError, "expected refusal for #{bad.inspect}") do
        P.coerce_discrete_int(bad)
      end
    end

    # Parameters.coerce for int applies discrete rounding + 2^24 bound.
    int_spec = { "type" => "int", "min" => -10, "max" => 10 }
    assert_equal 3, P.coerce(int_spec, 2.5)
    assert_equal(-2, P.coerce(int_spec, -2.5))
    assert_equal 0, P.coerce(int_spec, 0.49999999999999994)
    assert_raises(ArgumentError) { P.coerce(int_spec, 16_777_216) }
    assert_raises(ArgumentError) { P.coerce(int_spec, -16_777_216) }
    assert_raises(ArgumentError) { P.coerce(int_spec, Float::NAN) }
    assert_raises(ArgumentError) { P.coerce(int_spec, Float::INFINITY) }
  end

  # ---- shaders pragma at all 3 precisions ----

  def test_shaders_pragma_three_precisions_and_errors
    effects = R.meta["effects"]

    ["1", "1.0", "1.0.353"].each do |ver|
      plan = D.compile_dsl("search synth\nshaders #{ver}\nsolid().write(o0)\nrender(o0)", effects)
      assert_equal ver, plan["shaders"], "precision #{ver}"
      assert_equal true, plan["legacy_1x"], "legacy_1x true for #{ver}"
    end

    plan_2x = D.compile_dsl("search synth\nsolid().write(o0)\nrender(o0)", effects)
    assert_nil plan_2x["shaders"]
    assert_equal false, plan_2x["legacy_1x"]

    # Invalid pragma placements and malformed versions fail closed.
    bad_programs = [
      "shaders 1\nsearch synth\nsolid().write(o0)\nrender(o0)",
      "search synth\nshaders 1\nshaders 1.0\nsolid().write(o0)\nrender(o0)",
      "search synth\nsolid().write(o0)\nshaders 1\nrender(o0)",
      "search synth\nshaders 2\nsolid().write(o0)\nrender(o0)",
      "search synth\nshaders 1.0.353.1\nsolid().write(o0)\nrender(o0)",
      "search synth\nshaders 1 .0\nsolid().write(o0)\nrender(o0)",
      "search synth\nshaders 1.0 extra\nsolid().write(o0)\nrender(o0)",
      "search synth\nshaders\n1.0\nsolid().write(o0)\nrender(o0)",
    ]
    bad_programs.each do |src|
      assert_raises(D::Error, "expected refusal for: #{src.inspect}") do
        D.compile_dsl(src, effects)
      end
    end

    # Contextual start: shaders() as an effect call is not treated as a directive.
    custom = effects.merge(
      "synth/shaders" => {
        "namespace" => "synth", "func" => "shaders", "kind" => "generator",
        "domain" => "image", "params" => {}, "paramOrder" => [], "textures" => {}, "passes" => []
      }
    )
    plan_call = D.compile_dsl("search synth\nshaders().write(o0)\nrender(o0)", custom)
    assert_nil plan_call["shaders"]
    assert_equal "synth/shaders", plan_call["chains"][0]["steps"][0]["effect_id"]
  end

  # ---- _id: state keying, duplicate refusal, and CpuRenderer state API ----

  def test_element_id_state_keying_and_duplicate_rejection
    effects = R.meta["effects"]
    plan = D.compile_dsl(
      "search synth, filter\nnoise(_id: \"src1\", seed: 1).invert(_id: \"inv1\").write(o0)\nrender(o0)",
      effects
    )
    steps = plan["chains"][0]["steps"]
    assert_equal "src1", steps[0]["element_id"]
    assert_equal "inv1", steps[1]["element_id"]

    # CpuRenderer identity-keyed state helpers.
    renderer = NoisemakerCpu::CpuRenderer.new
    assert_equal "id_src1@synth/noise", NoisemakerCpu::CpuRenderer.key_of(steps[0], 0)
    unkeyed = { "kind" => "effect", "effect_id" => "synth/noise" }
    assert_equal "node_3", NoisemakerCpu::CpuRenderer.key_of(unkeyed, 3)

    spec = { "textures" => { "global_ca_state" => {} } }
    old_keys = renderer.state_keys_of(unkeyed, 0, spec)
    new_keys = renderer.state_keys_of({ "kind" => "effect", "effect_id" => "synth/cellularAutomata", "element_id" => "caA" }, 0, spec)
    assert_equal({ "global_ca_state" => "node_0_global_ca_state" }, old_keys)
    assert_equal({ "global_ca_state" => "id_caA@synth/cellularAutomata_global_ca_state" }, new_keys)
    renderer.state_buffers["node_0_global_ca_state"] = :buf
    assert_equal true, renderer.move_state(old_keys, new_keys)
    assert_equal :buf, renderer.state_buffers["id_caA@synth/cellularAutomata_global_ca_state"]
    refute renderer.state_buffers.key?("node_0_global_ca_state")

    # Duplicate _id:, empty _id:, and non-string _id: are refused.
    [
      "search synth, filter\nnoise(_id: \"dup\").invert(_id: \"dup\").write(o0)\nrender(o0)",
      "search synth\nnoise(_id: \"\").write(o0)\nrender(o0)",
      "search synth\nnoise(_id: 42).write(o0)\nrender(o0)",
    ].each do |bad|
      assert_raises(D::Error, "expected refusal for: #{bad.inspect}") do
        D.compile_dsl(bad, effects)
      end
    end
  end

  # ---- State scope isolation and cooperatingGroups ----

  def test_state_scope_isolation_and_cooperating_groups
    # 2D cellularAutomata and 3D cellularAutomata3d both use global_ca_state,
    # yet must never share state by name match alone.
    ca2d = R.meta["effects"]["synth/cellularAutomata"]
    ca3d = R.meta["effects"]["synth3d/cellularAutomata3d"]
    assert_nil NoisemakerCpu::Iteration.cooperating_group_for(ca2d, "global_ca_state")
    assert_nil NoisemakerCpu::Iteration.cooperating_group_for(ca3d, "global_ca_state")
    refute NoisemakerCpu::Iteration.shared_global_texture?(ca2d, "global_ca_state")
    refute NoisemakerCpu::Iteration.shared_global_texture?(ca3d, "global_ca_state")

    # Declared cooperatingGroups opt in explicitly.
    writer = {
      "textures" => { "global_custom" => {} },
      "cooperatingGroups" => [
        { "group" => "customPair", "role" => "owner", "resources" => { "global_custom" => "read-write" } },
      ],
    }
    reader = {
      "textures" => {},
      "cooperatingGroups" => [
        { "group" => "customPair", "role" => "consumer", "resources" => { "global_custom" => "read" } },
      ],
    }
    assert_equal "customPair", NoisemakerCpu::Iteration.cooperating_group_for(writer, "global_custom")["group"]
    assert_equal "customPair", NoisemakerCpu::Iteration.cooperating_group_for(reader, "global_custom")["group"]
    assert NoisemakerCpu::Iteration.shared_global_texture?(writer, "global_custom")
    assert NoisemakerCpu::Iteration.shared_global_texture?(reader, "global_custom")
  end

  # ---- Inline starters on 2.x vs shaders 1* legacy refusal ----

  def test_inline_starters_on_2x_and_legacy_1x_rejection
    effects = R.meta["effects"]

    # On 2.x, a starter with two surface inputs receives the chained image in its
    # first unset surface input in definition order, never overriding an authored input.
    starter_two_inputs = {
      "namespace" => "synth",
      "func" => "dualStarter",
      "kind" => "generator",
      "domain" => "image",
      "starter" => true,
      "params" => {
        "firstTex" => { "type" => "surface", "default" => "none" },
        "secondTex" => { "type" => "surface", "default" => "none" },
      },
      "paramOrder" => %w[firstTex secondTex],
      "textures" => {},
      "passes" => [],
    }
    no_inline_starter = {
      "namespace" => "synth", "func" => "noInlineStarter", "kind" => "generator",
      "domain" => "image", "starter" => false, "params" => {}, "paramOrder" => [],
      "textures" => {}, "passes" => [],
    }
    inline_mixer = {
      "namespace" => "mixer", "func" => "inlineMixer", "kind" => "mixer",
      "domain" => "image", "starter" => true,
      "params" => { "tex" => { "type" => "surface", "default" => "none" } },
      "paramOrder" => ["tex"], "textures" => {}, "passes" => [],
    }
    catalog = effects.merge(
      "synth/dualStarter" => starter_two_inputs,
      "synth/noInlineStarter" => no_inline_starter,
      "mixer/inlineMixer" => inline_mixer
    )

    plan_first = D.compile_dsl(
      "search synth\nsolid(color: #ff0000).dualStarter().write(o0)\nrender(o0)",
      catalog
    )
    step = plan_first["chains"][0]["steps"][1]
    assert_equal true, step["inline_starter"]
    assert_equal "@current", step["surfaces"]["firstTex"]
    refute step["surfaces"].key?("secondTex")

    assert_raises(D::Error, "starter: false generator refused mid-chain even on 2.x") do
      D.compile_dsl("search synth\nsolid().noInlineStarter().write(o0)\nrender(o0)", catalog)
    end

    plan_mixer = D.compile_dsl("search synth, mixer\nsolid().inlineMixer().write(o0)\nrender(o0)", catalog)
    sm = plan_mixer["chains"][0]["steps"][1]
    assert_equal true, sm["inline_starter"]
    assert_equal "@current", sm["surfaces"]["tex"]
    assert_raises(D::Error, "shaders 1 rejects starter: true mixer mid-chain") do
      D.compile_dsl("search synth, mixer\nshaders 1\nsolid().inlineMixer().write(o0)\nrender(o0)", catalog)
    end

    # When firstTex is explicitly authored, incoming image fills secondTex instead.
    plan_second = D.compile_dsl(
      "search synth\nsolid(color: #00ff00).write(o1)\nsolid(color: #ff0000).dualStarter(firstTex: o1).write(o0)\nrender(o0)",
      catalog
    )
    step2 = plan_second["chains"][1]["steps"][1]
    assert_equal ["surface", "o1"], step2["surfaces"]["firstTex"]
    assert_equal "@current", step2["surfaces"]["secondTex"]

    # A starter with no compatible surface input replaces the chain's image on 2.x.
    rendered = R.render_dsl(
      "search synth\nsolid(color: #ff0000).solid(color: #0000ff).write(o0)\nrender(o0)",
      width: 4, height: 4
    )
    rgba = rendered.to_rgba8.unpack("C4")
    assert_equal [0, 0, 255, 255], rgba

    # Under shaders 1*, inline starters keep 1.x refusal.
    ["1", "1.0", "1.0.353"].each do |ver|
      assert_raises(D::Error, "shaders #{ver} must reject inline generator") do
        D.compile_dsl("search synth\nshaders #{ver}\nsolid().solid().write(o0)\nrender(o0)", catalog)
      end
    end
  end

  # ---- F10: Particle surfaces forwarded from pointsEmit to downstream behaviors ----

  def test_particle_emitter_surfaces_forward_to_downstream_behaviors
    surf_a = NoisemakerCpu::Surface.new(4, 4)
    surf_b = NoisemakerCpu::Surface.new(4, 4)
    surf_override = NoisemakerCpu::Surface.new(4, 4)
    surfaces = { "o1" => surf_a, "o2" => surf_b, "o3" => surf_override }

    emit_def = {
      "textures" => { "global_xyz" => {} },
      "params" => {
        "heightTex" => { "type" => "surface", "default" => "none", "colorModeUniform" => "fieldActive" },
        "diffuseTex" => { "type" => "surface", "default" => "none", "colorModeUniform" => "diffuseActive" },
      },
    }
    behavior_def = {
      "textures" => {},
      "params" => {
        "heightTex" => { "type" => "surface", "default" => "none", "colorModeUniform" => "fieldActive" },
        "diffuseTex" => { "type" => "surface", "default" => "none", "colorModeUniform" => "diffuseActive" },
      },
    }

    emit_step = {
      "kind" => "effect", "effect_id" => "render/pointsEmit", "definition" => emit_def,
      "surfaces" => { "heightTex" => ["surface", "o1"], "diffuseTex" => ["surface", "o2"] }
    }
    b1 = { "kind" => "effect", "effect_id" => "points/flow", "definition" => behavior_def, "surfaces" => {} }
    b2 = {
      "kind" => "effect", "effect_id" => "points/flow", "definition" => behavior_def,
      "surfaces" => { "heightTex" => ["surface", "o3"] }
    }
    b3 = { "kind" => "effect", "effect_id" => "points/flow", "definition" => behavior_def, "surfaces" => {} }

    forwarded = R._particle_forwarded_surfaces(emit_step, nil, surfaces)
    assert_equal surf_a, forwarded["heightTex"]
    assert_equal surf_b, forwarded["diffuseTex"]

    in1 = R._iteration_step_inputs(b1, nil, surfaces, nil, particle_surfaces: forwarded)
    assert_equal surf_a, in1["heightTex"]
    assert_equal surf_b, in1["diffuseTex"]

    # Explicit override on b2 wins for b2 only; b3 still sees emitter's surf_a.
    in2 = R._iteration_step_inputs(b2, nil, surfaces, nil, particle_surfaces: forwarded)
    assert_equal surf_override, in2["heightTex"]
    assert_equal surf_b, in2["diffuseTex"]

    in3 = R._iteration_step_inputs(b3, nil, surfaces, nil, particle_surfaces: forwarded)
    assert_equal surf_a, in3["heightTex"]
    assert_equal surf_b, in3["diffuseTex"]

    # Compiled DSL precedence: emitter forwarding overrides default: "inputTex",
    # while explicit override and explicit `none` both take precedence.
    surf_chain = NoisemakerCpu::Surface.new(4, 4)
    dsl_catalog = R.meta["effects"].merge(
      "render/testEmit" => {
        "namespace" => "render", "func" => "testEmit", "kind" => "filter", "domain" => "image",
        "iterated" => true, "textures" => { "global_xyz" => {} }, "passes" => [],
        "params" => {
          "heightTex" => { "type" => "surface", "default" => "none" },
          "diffuseTex" => { "type" => "surface", "default" => "none" },
        },
        "paramOrder" => %w[heightTex diffuseTex],
      },
      "points/testFlow" => {
        "namespace" => "points", "func" => "testFlow", "kind" => "filter", "domain" => "image",
        "textures" => {}, "passes" => [],
        "params" => {
          "heightTex" => { "type" => "surface", "default" => "inputTex" },
          "diffuseTex" => { "type" => "surface", "default" => "none" },
        },
        "paramOrder" => %w[heightTex diffuseTex],
      }
    )
    plan = D.compile_dsl(
      "search synth, render, points\n" \
      "solid().write(o1)\nsolid().write(o2)\nsolid().write(o3)\n" \
      "solid().testEmit(heightTex: read(o1), diffuseTex: read(o2))" \
      ".testFlow()" \
      ".testFlow(diffuseTex: none)" \
      ".testFlow(heightTex: read(o3))" \
      ".write(o0)\nrender(o0)",
      dsl_catalog
    )
    steps = plan["chains"][3]["steps"].map do |st|
      st["kind"] == "effect" ? st.merge("definition" => dsl_catalog[st["effect_id"]]) : st
    end
    dsl_fwd = R._particle_forwarded_surfaces(steps[1], surf_chain, surfaces)

    f1 = R._iteration_step_inputs(steps[2], surf_chain, surfaces, nil, particle_surfaces: dsl_fwd)
    assert_equal surf_a, f1["heightTex"]
    assert_equal surf_b, f1["diffuseTex"]

    f2 = R._iteration_step_inputs(steps[3], surf_chain, surfaces, nil, particle_surfaces: dsl_fwd)
    assert_equal surf_a, f2["heightTex"]
    assert_nil f2["diffuseTex"]

    f3 = R._iteration_step_inputs(steps[4], surf_chain, surfaces, nil, particle_surfaces: dsl_fwd)
    assert_equal surf_override, f3["heightTex"]
    assert_equal surf_b, f3["diffuseTex"]
  end

  # ---- Portable v2 admission, pass normalization, and param aliases ----

  def test_portable_v2_admission_and_definition_fields_and_aliases
    require_relative "../lib/noisemaker_cpu/portable"
    port = NoisemakerCpu::Portable

    # Legacy (no format/version) passes through.
    legacy = { "func" => "solid", "passes" => [] }
    assert_equal legacy, port.assert_supported_portable_definition(legacy, "synth/solid")

    # Portable v1 and v2 admitted.
    v1 = { "format" => "noisemaker-portable-effect", "version" => 1, "passes" => [] }
    v2 = { "format" => "noisemaker-portable-effect", "version" => 2, "passes" => { "main" => { "name" => "main" } } }
    assert_equal v1, port.assert_supported_portable_definition(v1, "synth/v1")
    assert_equal v2, port.assert_supported_portable_definition(v2, "synth/v2")
    assert_equal [{ "name" => "main" }], port.normalize_passes(v2["passes"])

    # Unsupported format or version fails closed.
    [
      { "format" => "other", "version" => 2 },
      { "format" => "noisemaker-portable-effect", "version" => 0 },
      { "format" => "noisemaker-portable-effect", "version" => 3 },
      { "format" => "noisemaker-portable-effect", "version" => "2" },
      { "format" => "noisemaker-portable-effect", "version" => true },
      { "format" => "noisemaker-portable-effect", "version" => 2.0 },
    ].each do |bad|
      assert_raises(ArgumentError, "expected refusal for #{bad.inspect}") do
        port.assert_supported_portable_definition(bad, "synth/bad")
      end
    end

    # Direct API Parameters.normalize honors paramAliases (canonical wins).
    aliased_eff = {
      "namespace" => "filter",
      "func" => "testAlias",
      "params" => { "amount" => { "type" => "float", "default" => 0.5 } },
      "paramAliases" => { "strength" => "amount" },
    }
    assert_in_delta 0.75, P.normalize(aliased_eff, { "strength" => 0.75 })["amount"], 1e-6
    assert_in_delta 0.25, P.normalize(aliased_eff, { "strength" => 0.75, "amount" => 0.25 })["amount"], 1e-6
  end
end
