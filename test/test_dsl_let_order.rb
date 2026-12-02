# frozen_string_literal: true

# Port of noisemaker-for-cpu test/dsl-let-order.test.js, adapted to the Ruby
# API. Mirrors upstream commit 9cc041d0 (statement-order lets): a chain sees
# only the lets declared at or before its own statement index, a later let of
# the same name reassigns it for later chains, and reading a pending name
# reports S003. Lets may still refer to each other in any order.

require "minitest/autorun"
require "json"
require "open3"
require_relative "../lib/noisemaker_cpu/dsl"

D = NoisemakerCpu::DSL unless defined?(D)
EFFECTS = JSON.parse(
  File.binread(File.expand_path("../lib/noisemaker_cpu/bundle/metadata.json", __dir__))
)["effects"] unless defined?(EFFECTS)

def compile(source)
  D.compile_dsl(source, EFFECTS)
end

def error_message
  yield
  ""
rescue StandardError => e
  e.message
end

class TestDslLetOrder < Minitest::Test
  def test_a_chain_uses_the_latest_let_declared_before_it_and_reassignment_is_allowed
    program = compile(<<~DSL)
      search synth
      let x = 10
      noise(scaleX: x).write(o0)
      let x = 90
      noise(scaleX: x).write(o1)
    DSL
    assert_equal 10, program["chains"][0]["steps"][0]["params"]["scaleX"]
    assert_equal 90, program["chains"][1]["steps"][0]["params"]["scaleX"]
  end

  def test_a_chain_reading_a_let_declared_by_a_later_statement_reports_s003
    message = error_message do
      compile(<<~DSL)
        search synth
        noise(scaleX: x).write(o0)
        let x = 20
      DSL
    end
    assert_match(/Variable used before assignment: 'x'/, message)
  end

  def test_a_let_may_reference_a_later_let_inside_its_value_expression
    program = compile(<<~DSL)
      search synth
      let a = osc(type: oscKind.sine, speed: b)
      let b = 5
      noise(scaleX: a).write(o0)
    DSL
    descriptor = program["chains"][0]["steps"][0]["params"]["scaleX"]
    assert_equal "Oscillator", descriptor["type"]
    assert_equal 5, descriptor["speed"]
  end

  def test_a_bare_identifier_naming_a_later_let_reports_s003_at_declaration
    message = error_message do
      compile(<<~DSL)
        search synth
        let a = b
        let b = 5
        noise(scaleX: a).write(o0)
      DSL
    end
    assert_match(/Variable used before assignment: 'b'/, message)
  end

  def test_a_value_call_may_reference_a_later_let_in_its_arguments
    program = compile(<<~DSL)
      search synth
      let outer = osc(type: oscKind.sine, speed: inner)
      let inner = osc(type: oscKind.tri, speed: 2)
      noise(scaleX: outer).write(o0)
    DSL
    descriptor = program["chains"][0]["steps"][0]["params"]["scaleX"]
    assert_equal "Oscillator", descriptor["type"]
    assert_equal 0, descriptor["oscType"]
    assert_equal "Oscillator", descriptor["speed"]["type"]
    assert_equal 1, descriptor["speed"]["oscType"]
    assert_equal 2, descriptor["speed"]["speed"]
  end

  def test_a_cyclic_let_set_fails_with_a_cycle_report
    message = error_message do
      compile(<<~DSL)
        search synth
        let a = osc(type: oscKind.sine, speed: b)
        let b = osc(type: oscKind.tri, speed: a)
        noise(scaleX: a).write(o0)
      DSL
    end
    assert_match(/Automation cycle detected: a -> b -> a/, message)
  end

  def test_a_let_whose_bare_identifier_names_nothing_resolvable_reports_s003_at_declaration
    message = error_message do
      compile(<<~DSL)
        search synth
        let y = x
        noise().write(o0)
      DSL
    end
    assert_match(/Variable used before assignment: 'x'/, message)
  end

  REJECTED_ARITHMETIC_BODIES = [
    "let n = 2\nnoise(scaleX: n + 1).write(o0)",
    "let n = 2\nlet m = n + 1\nnoise(scaleX: m).write(o0)",
    "let n = 2\nnoise(scaleX: 1 + n).write(o0)",
    "let n = 2\nnoise(scaleX: -n).write(o0)",
  ].freeze

  # Port note: the JS test's fifth rejected body is `noise(scaleX: true + 1)`.
  # This port's boolean quirk (see the module header of
  # lib/noisemaker_cpu/dsl.rb) lowers DSL true/false to the Integers 1/0, so
  # that body compiles to scaleX 2 here where the JS parser raises
  # "Expected number"; the authority test below keeps the case.
  BOOLEAN_QUIRK_BODY = "noise(scaleX: true + 1).write(o0)".freeze

  ACCEPTED_ARITHMETIC_CASES = [
    ["noise(scaleX: 2 + 1).write(o0)", 3],
    ["let m = 2 * 3 - 1\nnoise(scaleX: m).write(o0)", 5],
    ["let n = 2\nnoise(scaleX: +n).write(o0)", 2],
  ].freeze

  def wrap_arithmetic_body(body)
    "search synth, filter\n#{body}\nrender(o0)"
  end

  def test_arithmetic_refuses_let_names_and_non_numeric_operands_while_literal_arithmetic_compiles
    REJECTED_ARITHMETIC_BODIES.each do |body|
      error = assert_raises(D::Error) { D.compile_dsl(wrap_arithmetic_body(body), EFFECTS) }
      assert_match(/Expected number/, error.message, body)
    end

    # The boolean-quirk body (see the Port note above): this port compiles it
    # to scaleX 2 where the JS parser raises "Expected number".
    quirk = compile(wrap_arithmetic_body(BOOLEAN_QUIRK_BODY))["chains"][0]["steps"][0]["params"]["scaleX"]
    assert_equal 2, quirk, BOOLEAN_QUIRK_BODY

    ACCEPTED_ARITHMETIC_CASES.each do |body, expected|
      source = "search synth\n#{body}\nrender(o0)"
      assert_equal expected, compile(source)["chains"][0]["steps"][0]["params"]["scaleX"], body
    end
  end

  def test_arithmetic_operand_rules_match_the_pinned_authority_compiler_when_available
    reference_root = ENV["NM_REFERENCE_ROOT"]
    skip "NM_REFERENCE_ROOT is not set" unless reference_root
    cpu_dir = ENV["NOISEMAKER_CPU_DIR"] || File.expand_path("../../noisemaker-for-cpu", __dir__)
    reference_compiler = File.join(cpu_dir, "scripts", "upstream", "reference-compiler.js")
    skip "the JavaScript oracle checkout is unavailable" unless File.file?(reference_compiler)
    skip "node is unavailable" unless system("node", "--version", out: File::NULL, err: File::NULL)

    rejected_bodies = REJECTED_ARITHMETIC_BODIES + [BOOLEAN_QUIRK_BODY]
    sources = (rejected_bodies + ACCEPTED_ARITHMETIC_CASES.map(&:first)).map do |body|
      wrap_arithmetic_body(body)
    end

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
    out, err, status = Open3.capture3("node", "--input-type=module", "-e", script, reference_compiler,
                                      JSON.generate(sources))
    assert status.success?, err
    outcomes = JSON.parse(out)
    assert_equal sources.length, outcomes.length

    rejected_bodies.zip(outcomes[0, rejected_bodies.length]).each do |body, (accepted, errors, _value)|
      assert_equal false, accepted, "authority should reject:\n#{body}"
      assert errors.any? { |message| message.include?("Expected number") },
             "authority errors for:\n#{body}\ngot: #{errors.join('; ')}"
      # The boolean-quirk body raises "Expected number" in the JS parser but
      # compiles here (see the Port note above); assert that outcome instead.
      if body == BOOLEAN_QUIRK_BODY
        quirk = D.compile_dsl(wrap_arithmetic_body(body), EFFECTS)["chains"][0]["steps"][0]["params"]["scaleX"]
        assert_equal 2, quirk, body
        next
      end
      error = assert_raises(D::Error) { D.compile_dsl(wrap_arithmetic_body(body), EFFECTS) }
      assert_match(/Expected number/, error.message, body)
    end

    ACCEPTED_ARITHMETIC_CASES.zip(outcomes[rejected_bodies.length..]).each do |(body, expected), (accepted, errors, ref_value)|
      assert_equal true, accepted, "authority should accept:\n#{body}\nerrors: #{errors.join('; ')}"
      port_value = D.compile_dsl(wrap_arithmetic_body(body), EFFECTS)["chains"][0]["steps"][0]["params"]["scaleX"]
      assert_equal expected, port_value, body
      assert_equal port_value, ref_value, body
    end
  end
end
