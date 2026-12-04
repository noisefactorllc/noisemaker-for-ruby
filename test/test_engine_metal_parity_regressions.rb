# frozen_string_literal: true

# Port of noisemaker-for-cpu 844c43676679's test/metal-parity-regressions.test.js
# (GAP-050 / Apple M4 Metal lowering): the runtime trig bits, filter/rotate's
# recorded WebGL2 captures, the chrome blur-radius lowering shape, and the
# noise-driven CRT byte delta. The cpu-side default-golden and capture-provenance
# checks need the cpu repo's parity goldens; the whole-port parity gate covers
# those against the pinned authority instead.
require "digest"
require "minitest/autorun"
require_relative "../lib/noisemaker_cpu"

class TestMetalParityRegressions < Minitest::Test
  def bits(value)
    [value].pack("e").unpack1("L<")
  end

  def from_bits(value)
    [value].pack("L<").unpack1("e")
  end

  def rt
    @rt ||= NoisemakerCpu::Runtime.new
  end

  def test_metal_trig_lowering_reproduces_measured_apple_m4_bits_across_all_quadrants
    k = rt.f32(rt.f32(Math::PI * 2) * rt.f32(1 / 360.0))
    expected_bits = [
      [30, 0xbf060a93, 0xbf000001, 0x3f5db3d7],
      [45, 0xbf490fdc, 0xbf3504f4, 0x3f3504f3],
      [-45, 0x3f490fdc, 0x3f3504f4, 0x3f3504f3],
      [60, 0xbf860a93, 0xbf5db3d8, 0x3efffffc],
      [90, 0xbfc90fdc, 0xbf800000, 0xb42eef4c],
      [135, 0xc016cbe5, 0xbf3504f0, 0xbf3504f5],
      [-135, 0x4016cbe5, 0x3f3504f0, 0xbf3504f5],
      [150, 0xc0278d37, 0xbefffffc, 0xbf5db3d8],
    ]
    expected_bits.each do |deg, rad_bits, sin_bits, cos_bits|
      rad = rt.f32(-deg * k)
      assert_equal rad_bits, bits(rad), "rad(#{deg} deg)"
      assert_equal sin_bits, bits(rt.metal_sin(rad)), "sin(#{deg} deg)"
      assert_equal cos_bits, bits(rt.metal_cos(rad)), "cos(#{deg} deg)"
    end
    assert_operator rt.metal_cos(rt.f32(-45 * k)).abs, :<,
                    rt.metal_sin(rt.f32(-45 * k)).abs

    [0, 15, 30, 45, 60, 90, 135, 180, 225, 270, 315, 360, -45, -90, -135, -180, -360].each do |deg|
      rad = rt.f32(-deg * k)
      assert_operator (rt.metal_sin(rad) - Math.sin(rad)).abs, :<, 1e-6, "sin(#{deg} deg)"
      assert_operator (rt.metal_cos(rad) - Math.cos(rad)).abs, :<, 1e-6, "cos(#{deg} deg)"
    end
    assert_equal 0.0, rt.metal_sin(0.0)
    assert_equal 0, bits(rt.metal_sin(0.0))
    assert_equal 0x80000000, bits(rt.metal_sin(-0.0))
    assert_equal 1.0, rt.metal_cos(0.0)
    assert_equal 1.0, rt.metal_cos(-0.0)
    assert_predicate rt.metal_sin(Float::NAN), :nan?
    assert_predicate rt.metal_cos(Float::INFINITY), :nan?
    assert_predicate rt.metal_cos(-Float::INFINITY), :nan?
  end

  # RGBA8 SHA-256 digests recorded from Chrome 158.0.8127.108 WebGL2 (ANGLE
  # Metal, Apple M4) at pinned upstream revision fbe0ff3f41dc78cb8956fb2003f870f50a083fa9,
  # time 0.25, seed 1 (noisemaker-for-cpu 844c43676679).
  def test_filter_rotate_matches_recorded_apple_m4_webgl2_captures_across_non_default_angles_and_sizes
    captures = [
      [135, 8, "eddc9fb47ee0dfc25fd19c8cf4373d682e2ce1851801f849820f34eef7d1c9e6"],
      [135, 32, "190932375dfa8b877e5c538f66c1552d4053c8be8bb8bae071ee76e02c6fe8d7"],
      [135, 64, "ffaea84b13ddc6374530d5f78ab22b052dfd8384a0e1ec61547b3a2ca0d070d1"],
      [-135, 8, "9cf1312bf0a6955d3edec8cb88a97de4320999b570b692bde74fc832530b263c"],
      [-135, 32, "48d43051d3ac9d3083f4cc507decfb3c94499e52f136a711f2234cd7f35c0bd8"],
      [-135, 64, "a0b7fd7fcf2766064b4987ffecff5fe737cade16585c0ee3972e39382d003adf"],
      [45, 8, "df784d6649cb075825b2950449ed9e927c1bfad99b2cdb9586eb548884b74839"],
      [45, 32, "8a36e60f9c3c8d9bdf71f64fa1250fa7d3dc71ed6f1f05bdd5e0c5eb34cdd75d"],
      [45, 64, "59dddcde00a408401dfbeb97a5813e608002421be668073ee56c6da9c2140489"],
      [-45, 32, "7bcb2bd277a0ea3d3ed4445bffb95ed2090ac2e8029224612afb1941aa4d3ba4"],
      [30, 32, "40ef9827e63a8acd340de912c1369d176d0c320feaec2580eebc2bd06fbc1516"],
      [60, 32, "45d2de18a805657746dbf2329af0ab9351ab19aaa39d8e2e870a00a648b8195a"],
    ]
    captures.each do |rotation, size, expected_sha256|
      result = NoisemakerCpu::Renderer.render_dsl(
        "search synth, filter\nnoise(seed: 1, ridges: true).rotate(rotation: #{rotation}, speed: 0).write(o0)",
        width: size, height: size, time: 0.25, seed: 1
      )
      assert_equal expected_sha256, Digest::SHA256.hexdigest(result.to_rgba8),
                   "rotate(#{rotation}) #{size}x#{size}"
    end
  end

  def test_chrome_blur_passes_lower_smoothness_division_via_float32_reciprocal_multiplication
    # The compiled chrome blur passes lower smoothness/100 via float32
    # reciprocal multiplication so smoothness=40 produces radius < 7 (six
    # taps); mirror of the cpu test's kernel-source assertion.
    %w[chBlurH chBlurV].each do |program|
      path = File.expand_path("../lib/noisemaker_cpu/bundle/kernels/ruby/filter__chrome__#{program}.rb", __dir__)
      source = File.read(path)
      assert_includes source, "rt.f(0.0099999997764825821)", program
    end
  end

  def test_noise_lowering_shifts_the_crt_output_by_exactly_one_byte
    # synth/noise lowers simplex octaves with Apple M4's hoisted base-x
    # coordinate, shifting upstream noise texel (5, 6).B at time 0.4 by one
    # float16 ulp and moving CRT output (6, 6).G from 210 to 209 while every
    # remaining byte still matches the M2 Metal capture hash (noisemaker-for-cpu
    # 844c43676679, cpu-special-effects.test.js).
    program = "noise(seed: 1, ridges: true).crt(seed: 5, speed: 2.5)"
    source = "search filter, synth\n\n#{program}\n  .write(o0)\n\nrender(o0)\n"
    rgba = NoisemakerCpu::Renderer.render_dsl(source, width: 8, height: 8, time: 0.4, seed: 1).to_rgba8
    assert_equal "219a6a6c1619005999c24666a82ce876a42b0b470eb8effe0e1a03e4d5c1e0f1",
                 Digest::SHA256.hexdigest(rgba), program
    offset = (6 * 8 + 6) * 4 + 1
    assert_equal 209, rgba.getbyte(offset)
    restored = rgba.dup
    restored.setbyte(offset, 210)
    assert_equal "6a70fb196c0b09d3220b97afcd23a85ba25d3094240a03b62c437361e4e2c2f7",
                 Digest::SHA256.hexdigest(restored),
                 "#{program} (M2 capture bytes outside the single noise-input ulp delta)"
  end
end
