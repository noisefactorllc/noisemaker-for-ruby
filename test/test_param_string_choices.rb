# frozen_string_literal: true

# String-parameter validation and choice resolution, mirroring the pinned CPU
# authority's `normalizeValue` string case (src/effects/definition.js): a
# string value is required, a bare or dotted choice key resolves to its
# canonical choice value, a canonical choice value passes through, and a value
# that is neither is rejected. A string parameter without declared choices
# accepts any string. filter/text declares every shape under test.

require "minitest/autorun"
require_relative "../lib/noisemaker_cpu"

class TestParamStringChoices < Minitest::Test
  RENDERER = NoisemakerCpu::Renderer

  def spec(name)
    RENDERER.meta.fetch("effects").fetch("filter/text").fetch("params").fetch(name)
  end

  def coerce(name, value)
    NoisemakerCpu::Parameters.coerce(spec(name), value)
  end

  def coerce_error(name, value)
    error = assert_raises(ArgumentError) { coerce(name, value) }
    error.message
  end

  def test_a_bare_choice_key_resolves_to_its_canonical_value
    assert_equal "sans-serif", coerce("font", "sansSerif")
    assert_equal "Nunito", coerce("font", "nunito")
    assert_equal "center", coerce("justify", "center")
    assert_equal "right", coerce("justify", "right")
  end

  def test_a_dotted_choice_key_resolves_to_its_canonical_value
    assert_equal "sans-serif", coerce("font", "font.sansSerif")
    assert_equal "Nunito", coerce("font", "font.nunito")
    assert_equal "center", coerce("justify", "justify.center")
  end

  def test_a_canonical_choice_value_passes_through
    assert_equal "Nunito", coerce("font", "Nunito")
    assert_equal "sans-serif", coerce("font", "sans-serif")
    assert_equal "center", coerce("justify", "center")
  end

  def test_a_non_string_value_is_rejected
    assert_includes coerce_error("font", 123), "expected a string"
    assert_includes coerce_error("font", []), "expected a string"
    assert_includes coerce_error("text", 123), "expected a string"
    assert_includes coerce_error("justify", :center), "expected a string"
  end

  def test_an_unknown_choice_is_rejected
    assert_includes coerce_error("font", "bogus"), "expected one of: nunito, sansSerif"
    assert_includes coerce_error("justify", "bogus"), "expected one of: left, center, right"
    assert_includes coerce_error("font", "Nunito.x"), "expected one of: nunito, sansSerif"
    assert_includes coerce_error("font", "font.sans-serif"), "expected one of: nunito, sansSerif"
  end

  def test_a_trailing_dot_and_an_empty_choice_value_are_rejected
    assert_includes coerce_error("justify", "center."), "expected one of: left, center, right"
    assert_includes coerce_error("font", ""), "expected one of: nunito, sansSerif"
  end

  def test_a_string_parameter_without_choices_accepts_any_string
    assert_equal "Hello World", coerce("text", "Hello World")
    assert_equal "", coerce("text", "")
    assert_equal "", coerce("style", "")
  end

  def test_a_missing_value_takes_the_declared_default
    assert_equal "Nunito", coerce("font", nil)
    assert_equal "center", coerce("justify", nil)
  end

  def test_normalize_resolves_and_validates_string_choices
    params = NoisemakerCpu::Parameters.normalize(
      RENDERER.meta.fetch("effects").fetch("filter/text"),
      { "text" => "hi", "font" => "sansSerif", "justify" => "justify.right" }
    )
    assert_equal "sans-serif", params["font"]
    assert_equal "right", params["justify"]

    error = assert_raises(ArgumentError) do
      NoisemakerCpu::Parameters.normalize(
        RENDERER.meta.fetch("effects").fetch("filter/text"), { "font" => "bogus" }
      )
    end
    assert_includes error.message, 'filter/text parameter "font"'
  end

  def test_render_effect_rejects_and_resolves_string_choices
    surface = RENDERER.render_effect(
      "filter/text", { text: "hi", font: "sansSerif", justify: "justify.center" },
      nil, width: 4, height: 4, seed: 1
    )
    assert_equal 4, surface.width

    assert_raises(ArgumentError) do
      RENDERER.render_effect("filter/text", { text: "hi", font: "bogus" }, nil, width: 4, height: 4)
    end
    assert_raises(ArgumentError) do
      RENDERER.render_effect("filter/text", { text: "hi", font: [] }, nil, width: 4, height: 4)
    end
  end

  def test_a_compiled_dsl_step_rejects_and_resolves_string_choices
    program = "search synth, filter\nsolid().text(text: \"hi\", font: sansSerif).write(o0)\nrender(o0)"
    plan = NoisemakerCpu::DSL.compile_dsl(program, RENDERER.meta.fetch("effects"))
    text_step = plan["chains"][0]["steps"].find { |step| step["params"].is_a?(Hash) && step["params"].key?("font") }
    assert_equal "sansSerif", text_step["params"]["font"]

    textures = { "textTex" => NoisemakerCpu::Surface.new(4, 4) }
    surface = RENDERER.render_dsl(program, width: 4, height: 4, seed: 1, external_textures: textures)
    assert_equal 4, surface.width

    bogus = "search synth, filter\nsolid().text(text: \"hi\", font: bogus).write(o0)\nrender(o0)"
    assert_raises(ArgumentError) do
      RENDERER.render_dsl(bogus, width: 4, height: 4, external_textures: textures)
    end

    numeric = "search synth, filter\nsolid().text(text: \"hi\", font: 123).write(o0)\nrender(o0)"
    assert_raises(ArgumentError) do
      RENDERER.render_dsl(numeric, width: 4, height: 4, external_textures: textures)
    end
  end
end
