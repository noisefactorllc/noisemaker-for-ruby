# frozen_string_literal: true

# Port of noisemaker-for-cpu test/dsl-let-cycles.test.js, adapted to the Ruby
# API. GAP-055: partial and call lets refuse direct and indirect declaration-
# time cycles (S001), matching upstream validator.js's declaration-time
# substitution, while non-cyclic partial lets, shadowed rebindings, overridden
# kwargs, and array literals stay accepted.

require "minitest/autorun"
require "json"
require "open3"
require_relative "../lib/noisemaker_cpu/dsl"

D = NoisemakerCpu::DSL unless defined?(D)
EFFECTS = JSON.parse(
  File.binread(File.expand_path("../lib/noisemaker_cpu/bundle/metadata.json", __dir__))
)["effects"] unless defined?(EFFECTS)

def wrap_program(body)
  "search synth, filter, mixer\n#{body}\nnoise().write(o0)\nrender(o0)\n"
end

CYCLIC_CASES = [
  ["let a = pick(noise(scaleX: a), solid())", "a -> a"],
  ["let a = pick(noise(scaleX: a).tint(), solid())", "a -> a"],
  ["let a = pick(solid(), noise(scaleX: a))", "a -> a"],
  ["let a = 3\nlet a = pick(noise(scaleX: a), solid())", "a -> a"],
  ["let a = #ff0000\nlet a = pick(noise(scaleX: a), solid())", "a -> a"],
  ["let a = noise(scaleX: a)", "a -> a"],
  ["let a = 3\nlet a = noise(scaleX: a)", "a -> a"],
  ["let a = noise(scaleX: 2)\nlet a = a(scaleY: a)", "a -> a"],
  ["let a = pick(noise().tint(color: vec3(a, 1, 1)), solid())", "a -> a"],
  ["let a = pick(noise(scaleX: osc(min: a)), solid())", "a -> a"],
  ["let a = pick(noise(scaleX: midi(1, min: a)), solid())", "a -> a"],
  ["let a = pick(noise(scaleX: audio(a, band: 0)), solid())", "a -> a"],
  ["let a = pick(noise(scaleX: pick(a, 2)), solid())", "a -> a"],
  ["let x = noise\nlet a = pick(x(scaleX: a), solid())", "a -> a"],
  ["let b = noise(scaleX: a)\nlet a = pick(b, solid())", "a -> b -> a"],
  ["let b = noise(scaleX: a)\nlet a = pick(solid().blendMode(tex: b), solid())", "a -> b -> a"],
  ["let b = osc(min: a)\nlet a = pick(noise(scaleX: b), solid())", "a -> b -> a"],
  ["let b = vec3(a, 1, 1)\nlet a = pick(noise().tint(color: b), solid())", "a -> b -> a"],
  ["let b = noise(scaleX: a)\nlet c = b(scaleY: 2)\nlet a = pick(c, solid())", "a -> c -> a"],
  ["let b = noise(scaleX: a)\nlet c = b\nlet a = pick(c, solid())", "a -> c -> a"],
  ["let b = noise(scaleX: a)\nlet c = noise(scaleX: b)\nlet a = pick(c, solid())", "a -> c -> a"],
  ["let a = pick(noise(scaleX: b), solid())\nlet b = noise(scaleX: c)\nlet c = noise(scaleX: a)", "c -> a -> b -> c"],
  ["noise().write(o0)\nlet a = pick(noise(scaleX: a), solid())", "a -> a"],
].freeze

ACCEPTED_CASES = [
  "let a = pick(noise(scaleX: 3), solid())",
  "let a = pick(noise(scaleX: 3).tint(), solid())",
  "let a = pick(noise(scaleX: a, scaleX: 3), solid())",
  "let a = pick(noise().tint(color: [a, 1, 1]), solid())",
  "let b = blendMode(tex: noise(scaleX: a))\nlet a = pick(solid().b(), solid())",
  "let a = noise(scaleX: 2)\nlet a = a(scaleY: 4)",
  "let a = 1\nlet b = noise(scaleX: a)\nlet a = pick(b, solid())",
  "let a = #ff0000\nlet b = noise(scaleX: a)\nlet c = b(scaleY: 2)\nlet a = pick(c, solid())",
  "let b = noise(scaleX: a)\nlet c = b(scaleX: 3)\nlet a = pick(c, solid())",
  "let b = noise(scaleX: a)\nlet a = 1\nlet c = b\nlet a = pick(c, solid())",
  "let a = pick(noise().subchain() { .tint(amount: a) }, solid())",
].freeze

class TestDslLetCycles < Minitest::Test
  def test_partial_and_call_lets_refuse_declaration_time_self_references_and_indirect_cycles
    CYCLIC_CASES.each do |body, cycle|
      error = assert_raises(D::Error) { D.compile_dsl(wrap_program(body), EFFECTS) }
      assert_equal "S001", error.code, body
      assert_includes error.message, "Automation cycle detected: #{cycle}", body
    end
  end

  def test_non_cyclic_partial_lets_shadowed_rebindings_overridden_kwargs_and_array_literals_stay_accepted
    ACCEPTED_CASES.each do |body|
      assert D.compile_dsl(wrap_program(body), EFFECTS), body
    end
  end

  # The live check runs the pinned authority compiler over every case through
  # node (the oracle checkout's reference compiler against the pinned upstream
  # tree) when the reference roots are available, then requires this port to
  # agree on acceptance and on the cycle report.
  def test_declaration_time_cycle_checks_match_the_pinned_authority_compiler_when_available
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
        return [outcome.accepted, outcome.errors]
      })
      console.log(JSON.stringify(outcomes))
    JS
    bodies = CYCLIC_CASES.map(&:first) + ACCEPTED_CASES
    sources = bodies.map { |body| wrap_program(body) }
    out, err, status = Open3.capture3("node", "--input-type=module", "-e", script, reference_compiler,
                                      JSON.generate(sources))
    assert status.success?, err
    outcomes = JSON.parse(out)
    assert_equal sources.length, outcomes.length

    CYCLIC_CASES.zip(outcomes).each do |(body, cycle), (accepted, errors)|
      assert_equal false, accepted, "authority should reject:\n#{body}"
      assert errors.any? { |message| message.include?("Automation cycle detected: #{cycle}") },
             "authority errors for:\n#{body}\ngot: #{errors.join('; ')}"
      error = assert_raises(D::Error) { D.compile_dsl(wrap_program(body), EFFECTS) }
      assert_equal "S001", error.code, body
      assert_includes error.message, "Automation cycle detected: #{cycle}", body
    end

    ACCEPTED_CASES.zip(outcomes[CYCLIC_CASES.length..]).each do |body, (accepted, errors)|
      assert_equal true, accepted, "authority should accept:\n#{body}\nerrors: #{errors.join('; ')}"
      assert D.compile_dsl(wrap_program(body), EFFECTS), body
    end
  end
end
