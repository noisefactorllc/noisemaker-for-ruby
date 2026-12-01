# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/noisemaker_cpu"

class TestStringParameters < Minitest::Test
  Parameters = NoisemakerCpu::Parameters
  Renderer = NoisemakerCpu::Renderer

  def text_effect
    Renderer.meta.fetch("effects").fetch("filter/text")
  end

  def solid_surface
    Renderer.render_effect("synth/solid", {}, nil, width: 8, height: 8)
  end

  def render_text_direct(params)
    Renderer.render_effect("filter/text", params, { "inputTex" => solid_surface }, width: 8, height: 8).to_rgba8
  end

  def render_text_dsl(args)
    program = "search synth, filter\nsolid().text(#{args}).write(o0)\nrender(o0)\n"
    Renderer.render_dsl(program, width: 8, height: 8).to_rgba8
  end

  def test_normalizes_valid_string_choice_keys_and_preserves_canonical_values
    eff = text_effect
    {
      "nunito" => "Nunito",
      "font.nunito" => "Nunito",
      "anything.nunito" => "Nunito",
      "Nunito" => "Nunito",
      "sansSerif" => "sans-serif",
      "font.sansSerif" => "sans-serif",
      "anything.sansSerif" => "sans-serif",
      "sans-serif" => "sans-serif",
      "serif" => "serif",
      "font.serif" => "serif",
      "monospace" => "monospace",
      "cursive" => "cursive",
      "fantasy" => "fantasy",
    }.each do |input, expected|
      normalized = Parameters.normalize(eff, { "font" => input })
      assert_equal expected, normalized["font"], "font=#{input.inspect}"
    end

    {
      "left" => "left",
      "justify.left" => "left",
      "center" => "center",
      "justify.center" => "center",
      "anything.center" => "center",
      "right" => "right",
      "justify.right" => "right",
    }.each do |input, expected|
      normalized = Parameters.normalize(eff, { "justify" => input })
      assert_equal expected, normalized["justify"], "justify=#{input.inspect}"
    end
  end

  def test_preserves_free_form_string_parameters_and_omitted_defaults
    eff = text_effect
    ["", "Hello World", "font.sansSerif", "font.Nunito", "center.", "bogus"].each do |value|
      assert_equal value, Parameters.normalize(eff, { "text" => value })["text"], "text=#{value.inspect}"
      assert_equal value, Parameters.normalize(eff, { "style" => value })["style"], "style=#{value.inspect}"
    end

    assert_equal({}, Parameters.normalize(eff, {}))
    {
      "text" => "Hello World",
      "style" => "",
      "font" => "Nunito",
      "justify" => "center",
    }.each do |param, expected|
      assert_equal expected, Parameters.coerce(eff.fetch("params").fetch(param), nil), "omitted #{param}"
    end

    explicit_defaults = render_text_direct({ "text" => "Hello World", "style" => "", "font" => "Nunito", "justify" => "center" })
    assert_equal explicit_defaults, render_text_direct({})
    assert_equal explicit_defaults, render_text_direct(nil)
    assert_equal render_text_dsl('text: "Hello World", style: "", font: "Nunito", justify: "center"'), render_text_dsl("")
  end

  def test_rejects_non_string_values_on_all_string_parameters
    eff = text_effect
    automation = { "type" => "Oscillator", "oscType" => 0, "min" => 0, "max" => 1, "speed" => 1, "offset" => 0, "seed" => 1 }
    %w[text style font justify].each do |param|
      [nil, 123, 1.5, [], {}, true, false, :sansSerif, automation].each do |bad|
        err = assert_raises(ArgumentError, "#{param}=#{bad.inspect}") do
          Parameters.normalize(eff, { param => bad })
        end
        assert_includes err.message, "filter/text"
        assert_includes err.message, param
        assert_raises(ArgumentError, "sym #{param}=#{bad.inspect}") do
          Parameters.normalize(eff, { param.to_sym => bad })
        end
        assert_raises(ArgumentError, "direct #{param}=#{bad.inspect}") do
          render_text_direct({ "text" => "hi", param => bad })
        end
      end
    end

    [
      'text: 123',
      'text: "hi", style: 123',
      'text: "hi", font: 123',
      'text: "hi", justify: 123',
      'text: "hi", font: true',
      'text: "hi", font: vec2(1, 2)',
      'text: "hi", font: osc()',
    ].each do |args|
      assert_raises(ArgumentError, "dsl #{args}") { render_text_dsl(args) }
    end
  end

  def test_rejects_invalid_choice_strings_on_font_and_justify
    eff = text_effect
    invalid_fonts = ["bogus", "font.bogus", "font.Nunito", "font.sans-serif", "anything.Nunito", "font.", "nunito.", "sansSerif.", ".", ""]
    invalid_fonts.each do |bad|
      err = assert_raises(ArgumentError, "normalize font=#{bad.inspect}") do
        Parameters.normalize(eff, { "font" => bad })
      end
      assert_includes err.message, "filter/text"
      assert_includes err.message, "font"
      assert_raises(ArgumentError, "direct font=#{bad.inspect}") do
        render_text_direct({ "text" => "hi", "font" => bad })
      end
      assert_raises(ArgumentError, "dsl quoted font=#{bad.inspect}") do
        render_text_dsl(%(text: "hi", font: #{bad.inspect}))
      end
    end

    invalid_justifies = ["bogus", "justify.bogus", "justify.Center", "justify.", "center.", ".", ""]
    invalid_justifies.each do |bad|
      err = assert_raises(ArgumentError, "normalize justify=#{bad.inspect}") do
        Parameters.normalize(eff, { "justify" => bad })
      end
      assert_includes err.message, "filter/text"
      assert_includes err.message, "justify"
      assert_raises(ArgumentError, "direct justify=#{bad.inspect}") do
        render_text_direct({ "text" => "hi", "justify" => bad })
      end
      assert_raises(ArgumentError, "dsl quoted justify=#{bad.inspect}") do
        render_text_dsl(%(text: "hi", justify: #{bad.inspect}))
      end
    end

    [
      'text: "hi", font: bogus',
      'text: "hi", font: font.bogus',
      'text: "hi", font: font.Nunito',
      'text: "hi", justify: bogus',
      'text: "hi", justify: justify.bogus',
    ].each do |args|
      assert_raises(ArgumentError, "dsl ident #{args}") { render_text_dsl(args) }
    end
  end

  def test_valid_choice_keys_and_canonical_values_render_via_direct_and_dsl
    canonical_direct = render_text_direct({ "text" => "hi", "font" => "sans-serif", "justify" => "center" })
    assert_equal canonical_direct, render_text_direct({ "text" => "hi", "font" => "sansSerif", "justify" => "justify.center" })
    assert_equal canonical_direct, render_text_direct({ "text" => "hi", "font" => "font.sansSerif", "justify" => "anything.center" })

    canonical_dsl = render_text_dsl('text: "hi", font: "sans-serif", justify: "center"')
    assert_equal canonical_dsl, render_text_dsl('text: "hi", font: "sansSerif", justify: "justify.center"')
    assert_equal canonical_dsl, render_text_dsl('text: "hi", font: font.sansSerif, justify: justify.center')
    assert_equal canonical_dsl, render_text_dsl('text: "hi", font: sansSerif, justify: center')
    assert_equal canonical_dsl, render_text_dsl('text: "hi", font: "font.sansSerif", justify: "center"')
  end

  def test_string_coerce_edge_cases_without_default_or_with_empty_choices
    assert_raises(ArgumentError) { Parameters.coerce({ "type" => "string" }, nil) }
    assert_raises(ArgumentError) { Parameters.coerce({ "type" => "string", "choices" => {} }, "anything") }
  end
end
