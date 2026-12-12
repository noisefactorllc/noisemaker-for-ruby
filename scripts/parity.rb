#!/usr/bin/env ruby
# frozen_string_literal: true

# Cross-language parity harness: render every bundled effect in Ruby vs the
# JS oracle (noisemaker-cpu `effect` CLI) at parity settings, and categorize.
#
# Usage: ruby scripts/parity.rb [--only id,id] [--size N] [--volume-size N]
#
require "fileutils"
require "tmpdir"
require "optparse"
require_relative "oracle"

require_relative "../lib/noisemaker_cpu/external_input"
require_relative "../lib/noisemaker_cpu/png"
require_relative "../lib/noisemaker_cpu/renderer"
require_relative "../lib/noisemaker_cpu/surface"

cpu_dir = NoisemakerOracle::ROOT
cli = NoisemakerOracle::CLI
oracle_error = begin
  NoisemakerOracle.verify!
  nil
rescue StandardError => error
  error.message
end

size = 8
seed = 1
render_time = 0.25
only = nil
volume_size = 16
OptionParser.new do |opts|
  opts.on("--only IDS") { |value| only = value.split(",").to_h { |id| [id, true] } }
  opts.on("--size N", Integer) { |value| size = value }
  opts.on("--volume-size N", Integer) { |value| volume_size = value }
end.parse!
abort "sizes must be positive integers" unless size.positive? && volume_size.positive?
abort "unexpected arguments: #{ARGV.join(' ')}" unless ARGV.empty?

tmp = Dir.mktmpdir
at_exit { FileUtils.remove_entry(tmp) }
ext_png = File.join(tmp, "ph_ext.png")
ext_tex = nil

# The five reactive/mesh authority cases (scripts/parity/reactive-fixtures.js
# on the CPU side): both engines run the exact DSL program the oracle repo's
# parity fixtures run, with the deterministic external-input fixtures bound.
# The sources and fixtures are shared with scripts/parity-sweep.rb, which
# qualifies the same cases with nondefault parameters.
require_relative "reactive_fixtures"

require "digest"
require "fileutils"

# The pinned oracle renders deterministically at its locked revision, so its
# per-case goldens are cached outside the repo, keyed by the oracle revision
# and a digest of every render input. A cache hit must be byte-identical to
# a fresh render by construction; the port side is always rendered fresh and
# compared byte-exact against it.
def trace(line)
  return unless (t = ENV["NM_PARITY_TRACE"])
  File.write(t, "#{line}\n", mode: "a")
end

golden_info = nil
golden_path = lambda do |digest|
  unless golden_info
    rev = IO.popen(["git", "-C", cpu_dir, "rev-parse", "HEAD"], &:read).to_s.strip
    base = ENV["NOISEMAKER_PARITY_CACHE"] || "/tmp/noisemaker-parity-cache"
    golden_info = rev.empty? ? false : File.join(base, "goldens", rev)
  end
  return nil unless golden_info
  
  File.join(golden_info, digest)
end
golden_save = lambda do |path, bytes|
  next unless path
  begin
    FileUtils.mkdir_p(File.dirname(path))
    golden_tmp = "#{path}.tmp#{$$}"
    File.binwrite(golden_tmp, bytes)
    File.rename(golden_tmp, path)
  rescue SystemCallError
    nil
  end
end

# Deterministic non-uniform 8-bit texture for external-texture effects
# (text/media) -- a solid would hide texture-orientation/sampling divergence.
ext_texture = lambda do
  return ext_tex if ext_tex

  d = []
  (0...size).each do |y|
    (0...size).each do |x|
      d << x.fdiv([size - 1, 1].max) << y.fdiv([size - 1, 1].max) << ((x + y) % size).fdiv([size - 1, 1].max) << 1.0
    end
  end
  surf = NoisemakerCpu::Surface.new(size, size, d)
  File.binwrite(ext_png, NoisemakerCpu::PNG.encode_png(surf))
  ext_tex = NoisemakerCpu::PNG.decode_png(File.binread(ext_png))
  ext_tex
end

js_effect = lambda do |effect_id, out, input_png, params|
  raise oracle_error if oracle_error
  # The reactive/mesh cases bind deterministic external-input fixtures, which
  # the `effect` CLI cannot (its random pools exclude them); render them
  # through the pinned oracle's own renderer with the oracle's fixture
  # module (scripts/oracle-external-input.mjs).
  if (external_source = EXTERNAL_INPUT_SOURCES[effect_id])
    cmd = ["node", File.expand_path("oracle-external-input.mjs", __dir__), effect_id, out,
           "--width", size.to_s, "--height", size.to_s, "--seed", seed.to_s, "--time", render_time.to_s]
    # The module finds the oracle only through NOISEMAKER_CPU_DIR; pass the
    # checkout located above, which may be the default sibling path.
    gpath = golden_path.call(Digest::SHA256.hexdigest("ext\0#{effect_id}\0#{size}\0#{seed}\0#{render_time}\0#{external_source}"))
    trace("golden-ext #{effect_id} #{gpath ? (File.file?(gpath) ? 'HIT' : 'miss') : 'off'}")
    if gpath && File.file?(gpath)
      return NoisemakerCpu::PNG.decode_png(File.binread(gpath))
    end
    _stdout, stderr, status = Open3.capture3({ "NOISEMAKER_CPU_DIR" => cpu_dir }, *cmd, stdin_data: external_source)
    raise "oracle failed: #{stderr}" unless status.success?

    ext_bytes = File.binread(out)
    golden_save.call(gpath, ext_bytes)
    return NoisemakerCpu::PNG.decode_png(ext_bytes)
  end
  program = NoisemakerOracle.particle_program(NoisemakerCpu::Renderer.meta["effects"].fetch(effect_id), params)
  gpath = golden_path.call(Digest::SHA256.hexdigest(Marshal.dump(
    ["fx", effect_id, size, seed, render_time, (params || {}).sort, program,
     input_png && File.binread(input_png)]
  )))
  if gpath && File.file?(gpath)
    trace("golden-hit #{effect_id}")
    return NoisemakerCpu::PNG.decode_png(File.binread(gpath))
  end
  trace("golden-miss #{effect_id}")
  cmd = ["node", cli, "effect", effect_id,
         "--width", size.to_s, "--height", size.to_s, "--seed", seed.to_s, "--time", render_time.to_s,
         "--output", out]
  cmd += ["--input", input_png] if input_png
  if program
    cmd[2, 2] = ["render", "-"]
  else
    params.each { |name, value| cmd += ["--param", "#{name}=#{value}"] }
  end
  _stdout, stderr, status = Open3.capture3({ "NOISEMAKER_CPU_DIR" => cpu_dir }, *cmd,
                                           chdir: cpu_dir, stdin_data: program || "")
  raise "oracle failed: #{stderr}" unless status.success?

  bytes =
    begin
      File.binread(out)
    rescue SystemCallError
      raise "oracle wrote nothing\n"
    end
  golden_save.call(gpath, bytes)
  NoisemakerCpu::PNG.decode_png(bytes)
end

solid = lambda do |color = nil|
  NoisemakerCpu::Renderer.render_effect(
    "synth/solid", (color.nil? ? {} : { "color" => color }), nil,
    width: size, height: size, seed: seed, time: render_time
  )
end

ruby_render = lambda do |effect_id, kind, ext, render_params|
  eff = NoisemakerCpu::Renderer.meta["effects"].fetch(effect_id)
  if (external_source = EXTERNAL_INPUT_SOURCES[effect_id])
    return NoisemakerCpu::Renderer.render_dsl(
      external_source, width: size, height: size, seed: seed, time: render_time,
      external_inputs: REACTIVE_FIXTURES.fetch(effect_id)
    )
  end
  program = NoisemakerOracle.particle_program(eff, render_params)
  if program
    return NoisemakerCpu::Renderer.render_dsl(program, width: size, height: size, seed: seed, time: render_time)
  end
  domain = eff["domain"] || "image"
  unless domain == "image"
    args = render_params.map { |name, value| "#{name}: #{value}" }.join(", ")
    call = "#{eff['func']}(#{args})"
    source =
      if domain == "loop-begin" || domain == "loop-end"
        loop_begin = domain == "loop-begin" ? call : "loopBegin(iterationCount: 1)"
        loop_end = domain == "loop-end" ? call : "loopEnd()"
        "search render, synth\nsolid().#{loop_begin}.#{loop_end}.write(o0)\nrender(o0)"
      else
        supplied_size = render_params["volumeSize"]
        volume_size = supplied_size || eff.dig("params", "volumeSize", "default") || 16
        search = "search synth3d, filter3d, render"
        case domain
        when "volume-generator"
          "#{search}\n#{call}.render3d().write(o0)\nrender(o0)"
        when "volume-filter"
          "#{search}\nnoise3d(volumeSize: #{volume_size}).#{call}.render3d().write(o0)\nrender(o0)"
        else
          "#{search}\nnoise3d(volumeSize: #{volume_size}).#{call}.write(o0)\nrender(o0)"
        end
      end
    return NoisemakerCpu::Renderer.render_dsl(
      source, width: size, height: size, seed: seed, time: render_time
    )
  end
  if kind == "generator"
    inputs = ext ? { ext => ext_texture.call } : {}
    return NoisemakerCpu::Renderer.render_effect(effect_id, render_params, inputs,
                                                  width: size, height: size, seed: seed, time: render_time)
  end
  # Replicate the JS `effect` CLI: primary input is a default solid; each
  # surface param (mixers) gets solid(#f30 / #0cf), alternating by index.
  inputs = { "inputTex" => solid.call }
  inputs[ext] = ext_texture.call if ext
  params = eff["params"]
  order = (eff["paramOrder"] && !eff["paramOrder"].empty?) ? eff["paramOrder"] : params.keys.sort
  surf = order.select { |pn| params[pn].is_a?(Hash) && (params[pn]["type"] || "") == "surface" }
  surf.each_with_index do |pname, i|
    src = solid.call(i % 2 == 1 ? "#0cf" : "#f30")
    spec = params[pname]
    names = [spec["uniform"], spec["texture"], pname].compact.uniq
    names.each { |n| inputs[n] = src }
  end
  NoisemakerCpu::Renderer.render_effect(effect_id, render_params, inputs,
                                         width: size, height: size, seed: seed, time: render_time)
end

effects = NoisemakerCpu::Renderer.meta["effects"]
unknown_ids = only ? only.keys.reject { |eid| effects.key?(eid) }.sort : []
ids = effects.keys.sort.select { |eid| !only || only[eid] }

ok = []
diffs = []
errors = {}
oracle_err = []
exact = 0
ids.each do |eid|
  kind = effects[eid]["kind"]
  ext = effects[eid]["externalTexture"]
  render_params = {}
  if effects[eid]["iterated"]
    render_params["iterationCount"] = 1
    render_params["stateSize"] = 64 if effects[eid]["params"].key?("stateSize")
  end
  render_params["volumeSize"] = volume_size if effects[eid]["params"].key?("volumeSize")
  input_png = ext ? (ext_texture.call && ext_png) : nil
  js =
    begin
      js_effect.call(eid, File.join(tmp, "ph_js.png"), input_png, render_params)
    rescue StandardError => error
      warn "#{eid}: #{error.message}"
      nil
    end
  if js.nil?
    oracle_err << eid
    next
  end
  rb =
    begin
      ruby_render.call(eid, kind, ext, render_params)
    rescue StandardError => e
      key = (e.message.to_s.split("\n", 2).first || "")[0, 70]
      (errors[key] ||= []) << eid
      nil
    end
  next if rb.nil?

  ja = js.to_rgba8.unpack("C*")
  pa = rb.to_rgba8.unpack("C*")
  if ja.length != pa.length
    (errors["shape-mismatch"] ||= []) << eid
    next
  end
  d = 0
  ja.each_index do |i|
    x = (ja[i] - pa[i]).abs
    d = x if x > d
  end
  if d == 0
    ok << eid
    exact += 1
  else
    diffs << [eid, d]
  end
end

err_count = errors.values.sum(&:length)
printf("\n=== PARITY: %d/%d pass (byte-exact)  |  %d diff  |  %d runtime-error  |  %d oracle-error ===\n\n",
       ok.length, ids.length, diffs.length, err_count, oracle_err.length)
unless errors.empty?
  print "RUNTIME ERRORS (grouped):\n"
  errors.keys.sort_by { |msg| -errors[msg].length }.each do |msg|
    printf("  %3d  %s   e.g. %s\n", errors[msg].length, msg, errors[msg][0])
  end
end
unless diffs.empty?
  print "\nDIFFS (rendered but off):\n"
  sorted = diffs.sort_by { |d| -d[1] }
  take_n = diffs.length > 20 ? 20 : diffs.length
  sorted[0, take_n].each do |d|
    printf("  %4d  %s\n", d[1], d[0])
  end
end
unless oracle_err.empty?
  take_n = oracle_err.length > 5 ? 5 : oracle_err.length
  print "\nORACLE ERRORS (JS effect CLI failed): #{oracle_err.length}  e.g. #{oracle_err[0, take_n].join(" ")}\n"
end
print "\nUNKNOWN EFFECTS: #{unknown_ids.join(" ")}\n" unless unknown_ids.empty?
print "\nPASS: #{ok.length}  (byte-exact: #{exact})\n"

failed = ids.empty? || ok.length != ids.length || !diffs.empty? || !errors.empty? || !oracle_err.empty? || !unknown_ids.empty?
exit 1 if failed
