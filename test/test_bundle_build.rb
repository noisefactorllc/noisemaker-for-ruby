# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/noisemaker_cpu/transpiler/build"

class TestBundleBuild < Minitest::Test
  Build = NoisemakerCpu::Transpiler::Build
  CDN = NoisemakerCpu::Transpiler::CDN

  def setup
    @dir = Dir.mktmpdir("noisemaker-build-test-")
    @bundle = File.join(@dir, "bundle")
    @fetch = CDN.method(:fetch_effect)
    @effect = {
      "namespace" => "synth", "func" => "probe", "params" => {},
      "passes" => [{ "program" => "probe", "outputs" => { "fragColor" => "outputTex" } }],
      "programs" => { "probe" => "out vec4 fragColor; void main() { fragColor = vec4(0.0); }" }
    }
    effect = @effect
    CDN.define_singleton_method(:fetch_effect) { |_id| effect }
    Build.build(["synth/probe"], out_dir: @bundle)
    @before = snapshot
  end

  def teardown
    CDN.define_singleton_method(:fetch_effect, @fetch)
    FileUtils.remove_entry(@dir)
  end

  def snapshot
    Dir.glob("**/*", base: @bundle).select { |path| File.file?(File.join(@bundle, path)) }
      .to_h { |path| [path, File.binread(File.join(@bundle, path))] }
  end

  def test_rejected_drift_preserves_every_published_byte
    @effect["programs"]["probe"] = @effect["programs"]["probe"].sub("0.0", "0.5")
    assert_raises(StandardError, SystemExit) { Build.build(["synth/probe"], out_dir: @bundle) }
    assert_equal @before, snapshot
  end

  def test_fetch_failure_preserves_previous_bundle_and_fails
    CDN.define_singleton_method(:fetch_effect) { |_id| raise "network unavailable" }
    assert_raises(StandardError) { Build.build(["synth/probe"], out_dir: @bundle) }
    assert_equal @before, snapshot
  end

  def test_missing_effect_cannot_publish_an_empty_bundle
    CDN.define_singleton_method(:fetch_effect) { |_id| nil }
    assert_raises(StandardError) { Build.build(["synth/probe"], out_dir: @bundle) }
    assert_equal @before, snapshot
  end

  def test_a_missing_or_invalid_pass_cannot_publish_a_partial_effect
    [nil, "this is not a shader"].each do |source|
      @effect["passes"] << { "program" => "broken", "outputs" => { "fragColor" => "outputTex" } }
      @effect["programs"]["broken"] = source
      assert_raises(StandardError) { Build.build(["synth/probe"], out_dir: @bundle) }
      assert_equal @before, snapshot
      @effect["passes"].pop
    end
  end

  def test_empty_selection_cannot_erase_a_bundle
    assert_raises(ArgumentError) { Build.build([], out_dir: @bundle) }
    assert_equal @before, snapshot
  end

  def test_failed_install_restores_the_previous_bundle
    rename = File.method(:rename)
    bundle = @bundle
    File.define_singleton_method(:rename) do |source, target|
      raise Errno::EACCES, "simulated install failure" if source.end_with?("/bundle") && target == bundle
      rename.call(source, target)
    end
    assert_raises(Errno::EACCES) { Build.build(["synth/probe"], out_dir: @bundle) }
    assert_equal @before, snapshot
  ensure
    File.define_singleton_method(:rename, rename)
  end

  def test_interrupt_during_install_restores_the_previous_bundle
    rename = File.method(:rename)
    bundle = @bundle
    File.define_singleton_method(:rename) do |source, target|
      raise Interrupt if source.end_with?("/bundle") && target == bundle
      rename.call(source, target)
    end
    assert_raises(Interrupt) { Build.build(["synth/probe"], out_dir: @bundle) }
    assert_equal @before, snapshot
  ensure
    File.define_singleton_method(:rename, rename)
  end

  def test_failed_rollback_preserves_backup_for_recovery
    rename = File.method(:rename)
    bundle = @bundle
    File.define_singleton_method(:rename) do |source, target|
      raise Errno::EACCES, "simulated destination failure" if target == bundle
      rename.call(source, target)
    end
    error = assert_raises(StandardError) { Build.build(["synth/probe"], out_dir: @bundle) }
    backup = Dir.glob(File.join(@dir, ".noisemaker-build-*", "previous")).first
    refute_nil backup, "keep the only remaining copy when restoration is blocked"
    assert_equal @before.fetch("metadata.json"), File.binread(File.join(backup, "metadata.json"))
    assert_includes error.message, backup
  ensure
    File.define_singleton_method(:rename, rename)
  end

  def test_accepted_update_publishes_matching_kernel_and_lock
    @effect["programs"]["probe"] = @effect["programs"]["probe"].sub("0.0", "0.5")
    Build.build(["synth/probe"], out_dir: @bundle, update_lock: true)
    after = snapshot
    refute_equal @before.fetch("kernels/ruby/synth__probe__probe.rb"), after.fetch("kernels/ruby/synth__probe__probe.rb")
    lock = JSON.parse(after.fetch("bundle-lock.json"))
    assert_equal Digest::SHA256.hexdigest(@effect["programs"]["probe"]), lock["hashes"]["synth/probe:probe"]
  end

  # The pinned GLSL declares two different `uint hash_uint(uint)` bodies. Like
  # noisemaker-for-cpu 5b686a4, route them by body: the LCG-seeded mix goes to
  # rt.hash_uint_lcg, the murmur finalizer stays on rt.hash_uint.
  LCG_HASH_GLSL = <<~GLSL
    uint hash_uint(uint seed) {
        uint state = seed * 747796405u + 2891336453u;
        uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
        return (word >> 22u) ^ word;
    }
    float hash(uint seed) { return float(hash_uint(seed)) / 4294967295.0; }
  GLSL
  MURMUR_HASH_GLSL = <<~GLSL
    uint hash_uint(uint x) {
        x ^= x >> 16u; x *= 0x7feb352du; x ^= x >> 15u; x *= 0x846ca68bu; x ^= x >> 16u;
        return x;
    }
    float hash(uint seed) { return float(hash_uint(seed)) / 4294967295.0; }
  GLSL

  def test_hash_uint_routes_by_body
    lcg = Build._adapt_source("render/pointsEmit", "init", LCG_HASH_GLSL)
    assert_match(/uint hash_uint_lcg\(uint seed\)/, lcg)
    assert_match(/float\(hash_uint_lcg\(seed\)\)/, lcg)
    refute_match(/\bhash_uint\(/, lcg)
    murmur = Build._adapt_source("filter/texture", "texture", MURMUR_HASH_GLSL)
    assert_match(/float\(hash_uint\(seed\)\)/, murmur)
    refute_match(/hash_uint_lcg/, murmur)

    kernels = File.join(__dir__, "..", "lib", "noisemaker_cpu", "bundle", "kernels", "ruby")
    %w[render__pointsEmit__init points__buddhabrot__agent filter3d__flow3d__agent].each do |name|
      kernel = File.read(File.join(kernels, "#{name}.rb"))
      assert_match(/rt\.hash_uint_lcg\(/, kernel, name)
      refute_match(/rt\.hash_uint\(/, kernel, name)
    end
    assert_match(/rt\.hash_uint\(/, File.read(File.join(kernels, "filter__texture__texture.rb")))
  end


  # filter/rotate (CDN 1.5.17): the pinned rot program drives the full
  # rotate2D path that the Apple M4 Metal lowering rewrites.
  ROTATE_PARAMS = JSON.parse(<<~PARAMS)
    {"rotation": {"type": "float", "default": 45, "uniform": "rotation", "min": -180, "max": 180, "step": 0.01, "zero": 0, "ui": {"label": "rotation", "control": "slider"}}, "wrap": {"type": "int", "default": 1, "uniform": "wrap", "choices": {"mirror": 0, "repeat": 1, "clamp": 2}, "ui": {"label": "wrap", "control": "dropdown"}}, "speed": {"type": "int", "default": 0, "uniform": "speed", "min": -4, "max": 4, "zero": 0, "randMin": -2, "randMax": 2, "ui": {"label": "speed", "control": "slider"}}}
  PARAMS
  ROTATE_GLSL = <<~GLSL
    /*
     * Rotate image 0..1 (0..360 degrees)
     */

    #ifdef GL_ES
    precision highp float;
    #endif

    uniform sampler2D inputTex;
    uniform float rotation;
    uniform int wrap;
    uniform int speed;
    uniform float time;

    out vec4 fragColor;

    const float TAU = 6.283185307179586;

    mat2 rotate2D(float angle) {
        float c = cos(angle);
        float s = sin(angle);
        return mat2(c, -s, s, c);
    }

    void main() {
        ivec2 texSize = textureSize(inputTex, 0);
        vec2 uv = gl_FragCoord.xy / vec2(texSize);
    
        // Animate rotation: full continuous rotation
        float angle = rotation;
        if (speed != 0) {
            angle += time * 360.0 * float(speed);
        }

        // Center, correct aspect, rotate, uncorrect, uncenter
        float aspect = float(texSize.x) / float(texSize.y);
        vec2 center = vec2(0.5);
        uv -= center;
        uv.x *= aspect;
        uv = rotate2D(-angle * TAU / 360.0) * uv;
        uv.x /= aspect;
        uv += center;
    
        // Apply wrap mode
        if (wrap == 0) {
            // mirror
            uv = abs(mod(uv + 1.0, 2.0) - 1.0);
        } else if (wrap == 1) {
            // repeat
            uv = fract(uv);
        } else {
            // clamp
            uv = clamp(uv, 0.0, 1.0);
        }

        fragColor = texture(inputTex, uv);
    }

  GLSL

  def test_rotate_build_routes_trig_and_matrix_through_the_metal_lowering
    effect = {
      "id" => "filter/rotate", "namespace" => "filter", "func" => "rotate",
      "params" => ROTATE_PARAMS, "paramOrder" => %w[rotation wrap speed],
      "passes" => [{ "name" => "render", "program" => "rot",
                     "inputs" => { "inputTex" => "inputTex" },
                     "outputs" => { "fragColor" => "outputTex" } }],
      "textures" => {}, "programs" => { "rot" => ROTATE_GLSL },
    }
    CDN.define_singleton_method(:fetch_effect) { |_id, *_| effect }
    build_dir = File.join(@dir, "rotate-bundle")
    Build.build(["filter/rotate"], out_dir: build_dir)
    kernel = File.read(File.join(build_dir, "kernels", "ruby", "filter__rotate__rot.rb"))
    assert_includes kernel, "rt.metal_cos(angle)"
    assert_includes kernel, "rt.metal_sin(angle)"
    assert_includes kernel, "rt.metal_rotate_mat2_vec2(rotate2D__float.call("
    assert_includes kernel, "rt.f(0.0027777778450399637)"
    refute_includes kernel, "rt.component_wise('cos'"
    refute_includes kernel, "rt.matrix_mult_assign"
    # The same lowering ships in the installed bundle.
    installed = File.read(File.join(__dir__, "..", "lib", "noisemaker_cpu", "bundle",
                                    "kernels", "ruby", "filter__rotate__rot.rb"))
    assert_includes installed, "rt.metal_rotate_mat2_vec2(rotate2D__float.call("
  end

  # filter/chrome (CDN 1.5.17): the chBlurH blur-radius line is the site the
  # float32 reciprocal-product rewrite targets.
  CHROME_PARAMS = JSON.parse(<<~PARAMS)
    {"detail": {"type": "float", "default": 40, "uniform": "detail", "min": 0, "max": 100, "ui": {"label": "detail", "control": "slider"}}, "smoothness": {"type": "float", "default": 40, "uniform": "smoothness", "min": 0, "max": 100, "ui": {"label": "smoothness", "control": "slider"}}, "distortion": {"type": "float", "default": 30, "uniform": "distortion", "min": 0, "max": 100, "ui": {"label": "distortion", "control": "slider"}}}
  PARAMS
  CHROME_BLUR_GLSL = <<~GLSL
    /*
     * Chrome - horizontal Gaussian pass.
     *
     * Separable Gaussian blur of the source image. The blurred result
     * feeds chBlurV, and chMap reads its luminance as the height field driving
     * the self-distortion and oscillating tone curve.
     *
     * radius = mix(1.0, 16.0, smoothness/100): higher smoothness -> larger
     * blur radius -> coarser, larger chrome bands (Chrome's
     * "Smoothness" slider maps to feature scale).
     */

    #ifdef GL_ES
    precision highp float;
    #endif

    uniform sampler2D inputTex;
    uniform vec2 resolution;
    uniform float smoothness;

    out vec4 fragColor;

    void main() {
        vec2 uv = gl_FragCoord.xy / resolution;
        vec2 dirPx = vec2(1.0, 0.0);
        float radius = mix(1.0, 16.0, smoothness / 100.0);
        float sigma = max(radius * 0.5, 0.001);
        float fTaps = min(radius, 32.0);
        vec4 sum = texture(inputTex, uv);
        float wsum = 1.0;
        for (int i = 1; i <= 32; i++) {
            if (float(i) > fTaps) { break; }
            float w = exp(-float(i * i) / (2.0 * sigma * sigma));
            vec2 o = dirPx * float(i) / resolution;
            sum += (texture(inputTex, uv + o) + texture(inputTex, uv - o)) * w;
            wsum += 2.0 * w;
        }
        fragColor = sum / wsum;
    }

  GLSL

  def test_chrome_blur_radius_lowers_to_the_float32_reciprocal_product
    adapted = Build._adapt_source("filter/chrome", "chBlurH", CHROME_BLUR_GLSL)
    assert_includes adapted, "float(float(smoothness) * float(1.0 / 100.0))"
    refute_includes adapted, "smoothness / 100.0"
    effect = {
      "id" => "filter/chrome", "namespace" => "filter", "func" => "chrome",
      "params" => CHROME_PARAMS, "paramOrder" => %w[detail smoothness distortion],
      "passes" => [{ "name" => "blurH", "program" => "chBlurH",
                     "inputs" => { "inputTex" => "inputTex" },
                     "outputs" => { "fragColor" => "_chBlurH" } }],
      "textures" => { "_chBlurH" => { "width" => "input", "height" => "input", "format" => "rgba8unorm" } },
      "programs" => { "chBlurH" => CHROME_BLUR_GLSL },
    }
    CDN.define_singleton_method(:fetch_effect) { |_id, *_| effect }
    build_dir = File.join(@dir, "chrome-bundle")
    Build.build(["filter/chrome"], out_dir: build_dir)
    kernel = File.read(File.join(build_dir, "kernels", "ruby", "filter__chrome__chBlurH.rb"))
    assert_includes kernel, "rt.f(0.0099999997764825821)"
    refute_includes kernel, "rt.binary('/', rt.construct(1, _u_smoothness)"
    # The same lowering ships in the installed bundle.
    installed = File.read(File.join(__dir__, "..", "lib", "noisemaker_cpu", "bundle",
                                    "kernels", "ruby", "filter__chrome__chBlurH.rb"))
    assert_includes installed, "rt.f(0.0099999997764825821)"
  end

  # synth/noise: the simplex/octave split hoists the octave base x coordinate
  # and rounds the uv - i difference and p * TAU to float32.
  NOISE_GLSL = <<~GLSL
    float simplexValue(vec2 st, vec2 freq, float s, float blend) {
        vec2 i = floor(st * freq);
        vec2 uv = st * freq;
        uv.x += s;
        vec2 x0 = uv - i + dot(i, C.xx);
        return x0.x;
    }
    float periodicNoise(float p) {
        return map(cos(p * TAU), -1.0, 1.0, 0.0, 1.0);
    }
    void main() {
        fragColor = vec4(periodicNoise(p), 0.0, 0.0, 1.0);
    }
  GLSL
  NOISE_OCTAVE_GLSL = <<~GLSL
    vec3 generate_octave(vec2 st, vec2 freq, float s, float blend, float layer) {
        vec3 color = vec3(0.0);
        color.r = value(st, freq, s, blend);
        color.g = value(st, freq, s + 10.0, blend);
        color.b = value(st, freq, s + 20.0, blend);
        return color;
    }
  GLSL

  def test_noise_simplex_split_hoists_base_x_and_rounds_to_float32
    source = NOISE_GLSL + NOISE_OCTAVE_GLSL
    adapted = Build._adapt_source("synth/noise", "noise", source)
    assert_includes adapted, "simplexValueWithUvX(st, freq, float(float(st.x * freq.x) + s), blend)"
    assert_includes adapted, "vec2 x0 = vec2(float(uv.x - i.x), float(uv.y - i.y)) + dot(i, C.xx);"
    assert_includes adapted, "return map(cos(float(p * TAU)), -1.0, 1.0, 0.0, 1.0);"
    assert_includes adapted, "float baseX = float(float(st.x * freq.x) + s);"
    assert_includes adapted, "color.r = simplexValueWithUvX(st, freq, baseX, blend);"
  end
end

