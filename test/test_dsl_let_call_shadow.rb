# frozen_string_literal: true

# Port of noisemaker-for-cpu test/dsl-let-call-shadow.test.js, adapted to the
# Ruby API. Mirrors upstream commit a31e9a86 (GAP-108): resolveCall leaves a
# call unchanged when the name's symbol holds a value, so `let noise = 5`
# leaves the noise effect callable and the binding is substituted only in value
# positions. A callable partial or alias of the same name keeps the merge and
# rename behaviour. A binding name that answers no effect keeps refusing the
# call.

require "minitest/autorun"
require "json"
require "open3"
require_relative "../lib/noisemaker_cpu/dsl"

D = NoisemakerCpu::DSL unless defined?(D)
EFFECTS = JSON.parse(
  File.binread(File.expand_path("../lib/noisemaker_cpu/bundle/metadata.json", __dir__))
)["effects"] unless defined?(EFFECTS)

SHADOW_EFFECT = "search synth, filter\nlet noise = 5\nnoise(scaleX: noise).write(o0)\nrender(o0)"
SHADOW_FILTER = "search synth, filter\nlet invert = 2\nnoise(scaleX: invert).invert().write(o0)\nrender(o0)"
UNRESOLVED = "search synth\nlet nope = 5\nnope(scaleX: 1).write(o0)\nrender(o0)"

class TestDslLetCallShadow < Minitest::Test
  def compile(source)
    D.compile_dsl(source, EFFECTS)
  end

  def test_a_value_let_that_shares_an_effect_name_leaves_that_effect_callable
    program = compile(SHADOW_EFFECT)
    noise, written = program["chains"][0]["steps"]
    assert_equal "effect", noise["kind"]
    assert_equal "synth/noise", noise["effect_id"]
    assert_equal 5, noise["params"]["scaleX"]
    assert_equal "write", written["kind"]
  end

  def test_a_value_let_that_shares_a_filter_name_leaves_that_filter_callable_in_a_chain
    program = compile(SHADOW_FILTER)
    noise, invert = program["chains"][0]["steps"]
    assert_equal "synth/noise", noise["effect_id"]
    assert_equal 2, noise["params"]["scaleX"]
    assert_equal "effect", invert["kind"]
    assert_equal "filter/invert", invert["effect_id"]
  end

  def test_a_value_let_binding_that_shares_an_effect_name_is_still_substituted_in_value_positions
    program = compile("search synth\nlet scale = 7\nnoise(scaleX: scale, scaleY: scale).write(o0)\nrender(o0)")
    step = program["chains"][0]["steps"][0]
    assert_equal 7, step["params"]["scaleX"]
    assert_equal 7, step["params"]["scaleY"]
  end

  def test_a_partial_let_of_a_shadowed_effect_name_stays_callable
    program = compile("search synth\nlet noise = 5\nlet partial = noise(scaleX: 3)\npartial(scaleY: 9).write(o0)\nrender(o0)")
    step = program["chains"][0]["steps"][0]
    assert_equal "synth/noise", step["effect_id"]
    assert_equal 3, step["params"]["scaleX"]
    assert_equal 9, step["params"]["scaleY"]
  end

  def test_an_alias_let_stays_callable
    program = compile("search synth\nlet alias = noise\nalias(scaleX: 4).write(o0)\nrender(o0)")
    step = program["chains"][0]["steps"][0]
    assert_equal "synth/noise", step["effect_id"]
    assert_equal 4, step["params"]["scaleX"]
  end

  def test_a_value_let_that_names_no_resolvable_effect_still_refuses_the_call
    error = assert_raises(D::Error) { compile(UNRESOLVED) }
    assert_match(/Binding "nope" is not callable/, error.message)
  end

  def test_value_let_bindings_that_share_an_effect_name_match_the_pinned_authority_when_available
    reference_root = ENV["NM_REFERENCE_ROOT"]
    skip "NM_REFERENCE_ROOT is not set" unless reference_root
    cpu_dir = ENV["NOISEMAKER_CPU_DIR"] || File.expand_path("../../noisemaker-for-cpu", __dir__)
    reference_compiler = File.join(cpu_dir, "scripts", "upstream", "reference-compiler.js")
    skip "the JavaScript oracle checkout is unavailable" unless File.file?(reference_compiler)
    skip "node is unavailable" unless system("node", "--version", out: File::NULL, err: File::NULL)

    script = <<~JS
      import { pathToFileURL } from 'node:url'
      const module_ = await import(pathToFileURL(process.argv[1]).href)
      const reference = await module_.loadReferenceCompiler(process.env.NM_REFERENCE_ROOT)
      const sources = JSON.parse(process.argv[2])
      const outcomes = sources.map((source) => {
        const outcome = reference.compile(source)
        let value = null
        if (outcome.accepted) {
          const raw = outcome.result.plans[0].chain[0].args.scaleX
          value = raw && typeof raw === 'object' && '_varRef' in raw ? raw.value : raw
        }
        return [outcome.accepted, outcome.errors, value]
      })
      console.log(JSON.stringify(outcomes))
    JS
    accepted_sources = [SHADOW_EFFECT, SHADOW_FILTER,
                        "search synth\nlet noise = 5\nlet partial = noise(scaleX: 3)\npartial(scaleY: 9).write(o0)\nrender(o0)",
                        "search synth\nlet alias = noise\nalias(scaleX: 4).write(o0)\nrender(o0)"]
    sources = accepted_sources + [UNRESOLVED]
    out, err, status = Open3.capture3("node", "--input-type=module", "-e", script, reference_compiler,
                                      JSON.generate(sources))
    assert status.success?, err
    outcomes = JSON.parse(out)
    assert_equal sources.length, outcomes.length

    expected_scales = [5, 2]
    accepted_sources.zip(outcomes[0, accepted_sources.length]).each do |source, (accepted, _errors, ref_value)|
      assert_equal true, accepted, "authority should accept:\n#{source}"
      steps = compile(source)["chains"][0]["steps"]
      assert_equal "synth/noise", steps[0]["effect_id"]
      assert_equal ref_value, steps[0]["params"]["scaleX"] if ref_value
    end
    filter_steps = compile(SHADOW_FILTER)["chains"][0]["steps"]
    assert_equal "filter/invert", filter_steps[1]["effect_id"]
    [SHADOW_EFFECT, SHADOW_FILTER].zip(outcomes[0, 2]).each do |source, (_, _errors, ref_value)|
      assert_equal ref_value, compile(source)["chains"][0]["steps"][0]["params"]["scaleX"], source
    end
    partial_source = accepted_sources[2]
    alias_source = accepted_sources[3]
    assert_equal 9, compile(partial_source)["chains"][0]["steps"][0]["params"]["scaleY"], partial_source
    assert_equal 4, compile(alias_source)["chains"][0]["steps"][0]["params"]["scaleX"], alias_source

    # Upstream reports "Unknown effect" for the same refusal; the port keeps its
    # not-callable message for a binding name no effect answers.
    unresolved = outcomes[accepted_sources.length]
    assert_equal false, unresolved[0], "authority should reject the unresolved name"
    error = assert_raises(D::Error) { compile(UNRESOLVED) }
    assert_match(/Binding "nope" is not callable/, error.message)
  end
end
