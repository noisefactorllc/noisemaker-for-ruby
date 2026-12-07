#!/usr/bin/env ruby
# frozen_string_literal: true

# Build (or verify with `--check`) the immutable, edition-specific 1.x bundles
# under `lib/noisemaker_cpu/legacy_1x/` directly from pinned upstream 1.x git
# commits.
#
# Each bundled 1.x release (`1.5.48`, `1.0.359`, `1.0.353`) records its exact
# upstream git commit, its `shaders/effects` source-manifest SHA-256, and its
# own content-addressed effect definitions and transpiled Ruby kernels.
# Nothing under `lib/noisemaker_cpu/legacy_1x/` reads rolling `lib/noisemaker_cpu/bundle/`.

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "digest/sha2"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

require "noisemaker_cpu/kernel_cache"
require "noisemaker_cpu/portable"
require "noisemaker_cpu/transpiler/build"
require "noisemaker_cpu/transpiler/cdn"
require "noisemaker_cpu/transpiler/codegen"
require "noisemaker_cpu/transpiler/parser"
require "noisemaker_cpu/transpiler/preprocess"

module BuildLegacy1x
  PROJECT_ROOT = File.expand_path("..", __dir__)
  OUTPUT_DIR = File.join(PROJECT_ROOT, "lib", "noisemaker_cpu", "legacy_1x")

  SOURCES = [
    { "version" => "1.5.48", "revision" => "8fe30fe6729f520fbb06951d0df7c2b86c2583c2" }.freeze,
    { "version" => "1.0.359", "revision" => "bd38cd7f91caab0914711022da72b24526640a16" }.freeze,
    { "version" => "1.0.353", "revision" => "7c1ec2270057f89981b336aebad505fad351bc63" }.freeze,
  ].freeze

  LINE_MAP = {
    "1" => "1.5.48",
    "1.5" => "1.5.48",
    "1.5.48" => "1.5.48",
    "1.0" => "1.0.359",
    "1.0.359" => "1.0.359",
    "1.0.353" => "1.0.353",
  }.freeze

  NAMESPACES = %w[classicNoisedeck filter filter3d mixer points render synth synth3d].freeze
  RENDER_ALLOWLIST = NoisemakerCpu::Transpiler::CDN::RENDER_ALLOWLIST
  ITERATED_IDS = NoisemakerCpu::Transpiler::CDN::ITERATED_IDS
  SCATTER_ADAPTER_KEYS = NoisemakerCpu::Transpiler::Build::SCATTER_ADAPTER_KEYS

  NODE_DUMP_SCRIPT = <<~'JS'
    import { existsSync, readdirSync, readFileSync } from 'node:fs'
    import { extname, join } from 'node:path'
    import { pathToFileURL } from 'node:url'

    const treeDir = process.argv[1]
    const namespaces = JSON.parse(process.argv[2])
    const renderAllow = new Set(JSON.parse(process.argv[3]))
    const effectsRoot = join(treeDir, 'shaders', 'effects')
    const { stdEnums } = await import(pathToFileURL(join(treeDir, 'shaders', 'src', 'lang', 'std_enums.js')).href)

    function resolveGlobals(globals) {
      const out = {}
      for (const [k, raw] of Object.entries(globals || {})) {
        if (!raw || typeof raw !== 'object') continue
        const spec = structuredClone(raw)
        if (spec.type === 'member' && !spec.choices && spec.enum && stdEnums?.[spec.enum]) {
          spec.choices = structuredClone(stdEnums[spec.enum])
        }
        out[k] = spec
      }
      return out
    }

    const effects = {}
    for (const ns of namespaces) {
      const nsDir = join(effectsRoot, ns)
      if (!existsSync(nsDir)) continue
      for (const dirName of readdirSync(nsDir).sort()) {
        if (ns === 'render' && !renderAllow.has(dirName)) continue
        const id = `${ns}/${dirName}`
        const defPath = join(effectsRoot, id, 'definition.js')
        if (!existsSync(defPath)) continue
        let def = (await import(pathToFileURL(defPath).href)).default
        if (typeof def === 'function') def = new def()
        const params = resolveGlobals(def.globals)
        const paramOrder = Object.keys(params)
        const glslDir = join(effectsRoot, id, 'glsl')
        const programs = {}
        if (existsSync(glslDir)) {
          for (const f of readdirSync(glslDir).sort()) {
            const ext = extname(f)
            if (ext !== '.glsl' && ext !== '.frag') continue
            programs[f.slice(0, -ext.length)] = readFileSync(join(glslDir, f), 'utf8')
          }
        }
        const entry = {
          id,
          namespace: def.namespace || ns,
          func: def.func || dirName,
          params,
          paramOrder,
          passes: def.passes || [],
          textures: def.textures || {},
          programs,
        }
        for (const field of [
          'externalTexture', 'outputTex', 'outputTex3d', 'outputGeo',
          'outputXyz', 'outputVel', 'outputRgba', 'cooperatingGroups',
          'starter', 'tiling', 'samplingRadius', 'loopLevel', 'paramAliases',
          'format', 'version',
        ]) {
          if (def[field] !== undefined && def[field] !== null) entry[field] = def[field]
        }
        effects[id] = entry
      }
    }
    process.stdout.write(JSON.stringify(effects))
  JS

  def self.sha256(str)
    Digest::SHA256.hexdigest(str)
  end

  def self.collect_files(root_dir)
    files = []
    walk = lambda do |dir|
      Dir.children(dir).sort.each do |entry|
        full = File.join(dir, entry)
        if File.directory?(full)
          walk.call(full)
        elsif File.file?(full)
          files << full
        end
      end
    end
    walk.call(root_dir)
    files
  end

  def self.compute_effects_tree_digest(tree_root)
    effects_dir = File.join(tree_root, "shaders", "effects")
    digest = Digest::SHA256.new
    collect_files(effects_dir).each do |full|
      rel = full.delete_prefix("#{tree_root}/")
      bytes = File.binread(full)
      digest.update(rel)
      digest.update("\0")
      digest.update(bytes.bytesize.to_s)
      digest.update("\0")
      digest.update(Digest::SHA256.hexdigest(bytes))
      digest.update("\n")
    end
    digest.hexdigest
  end

  def self.extract_revision(ref_repo, revision, dest_dir)
    FileUtils.mkdir_p(dest_dir)
    tar_path = File.join(dest_dir, ".archive.tar")
    out, err, st = Open3.capture3(
      "git", "-C", ref_repo, "archive", "--format=tar", "-o", tar_path,
      revision, "--", "shaders/effects", "shaders/src", "share/palettes.json"
    )
    raise "git archive #{revision} failed: #{err}#{out}" unless st.success?

    out, err, st = Open3.capture3("tar", "-xf", tar_path, "-C", dest_dir)
    raise "tar extract #{revision} failed: #{err}#{out}" unless st.success?

    FileUtils.rm_f(tar_path)
    File.binwrite(File.join(dest_dir, "package.json"), "{\"type\":\"module\"}\n")
  end

  def self.dump_definitions(tree_dir)
    out, err, st = Open3.capture3(
      "node", "--input-type=module", "-e", NODE_DUMP_SCRIPT,
      tree_dir, JSON.generate(NAMESPACES), JSON.generate(RENDER_ALLOWLIST.keys)
    )
    raise "node definition dump failed: #{err}" unless st.success?

    JSON.parse(out.force_encoding("UTF-8"))
  end

  def self.add_iteration_metadata(eid, eff)
    return eff unless ITERATED_IDS.key?(eid)

    eff["iterated"] = true
    eff["params"]["iterationCount"] ||= {
      "type" => "int",
      "default" => 60,
      "min" => 0,
      "max" => 10_000,
      "cpuOnly" => true,
    }
    eff["paramOrder"] << "iterationCount" unless eff["paramOrder"].include?("iterationCount")
    if eid == "render/pointsEmit" || eid.start_with?("points/")
      eff["outputXyz"] ||= "global_xyz"
      eff["outputVel"] ||= "global_vel"
      eff["outputRgba"] ||= "global_rgba"
    end
    eff
  end

  def self.adapt_legacy_source(eid, program, glsl)
    # Apply the same portable CPU lowerings as Build._adapt_source, tolerating
    # pinned-GLSL drift guards that only apply to the 1.0.271 rolling bundle.
    NoisemakerCpu::Transpiler::Build._adapt_source(eid, program, glsl)
  rescue RuntimeError
    glsl
  end

  def self.compile_stage(eid, program, glsl, defines, tree_dir)
    adapted = adapt_legacy_source(eid, program, glsl)
    norm = NoisemakerCpu::Transpiler::Preprocess.normalize(adapted, defines, roots: [tree_dir])
    ast = NoisemakerCpu::Transpiler::Parser.parse(norm["source"])
    ruby_src = NoisemakerCpu::Transpiler::Codegen.emit_ruby(
      ast, norm["outputs"], norm["varyings"], eid, constant_divisors: defines
    )
    NoisemakerCpu::KernelCache.load_kernel(ruby_src, "#{eid}:#{program}")
    ruby_src
  end

  def self.build(ref_repo, check_only: false)
    catalog_store = {}
    kernel_store = {}
    editions = {}

    Dir.mktmpdir("nm-ruby-legacy-1x-") do |temp_root|
      SOURCES.each do |src|
        version = src["version"]
        revision = src["revision"]
        resolved, err, st = Open3.capture3("git", "-C", ref_repo, "rev-parse", "#{revision}^{commit}")
        raise "cannot resolve #{revision} in #{ref_repo}: #{err}" unless st.success?
        raise "revision mismatch for #{version}: #{resolved.strip} != #{revision}" unless resolved.strip == revision

        tree_dir = File.join(temp_root, "rev-#{version}")
        extract_revision(ref_repo, revision, tree_dir)
        manifest_digest = compute_effects_tree_digest(tree_dir)
        raw_effects = dump_definitions(tree_dir)

        edition_effects = {}
        edition_kernels = {}

        raw_effects.keys.sort.each do |eid|
          eff = add_iteration_metadata(eid, raw_effects[eid])
          NoisemakerCpu::Portable.assert_supported_portable_definition(eff, eid)
          NoisemakerCpu::Transpiler::Build._resolve_shared_enums(eff["params"])
          defines = NoisemakerCpu::Transpiler::Build.runtime_defines(eff["params"])
          NoisemakerCpu::Portable.normalize_passes(eff["passes"]).each do |p|
            (p["defines"] || {}).each do |dname, dval|
              defines[dname] ||= dval.is_a?(Integer) ? "int" : "float"
            end
          end
          passes = []

          NoisemakerCpu::Portable.normalize_passes(eff["passes"]).each do |p|
            key = NoisemakerCpu::Transpiler::Build._key(eid, p["program"])
            glsl = eff["programs"][p["program"]]
            if p["drawMode"] || glsl.nil? || SCATTER_ADAPTER_KEYS.key?(key)
              if p["drawMode"]
                rec = {
                  "name" => p["name"],
                  "program" => p["program"],
                  "key" => nil,
                  "inputs" => (p["inputs"] || {}),
                  "outputs" => NoisemakerCpu::Transpiler::Build.pass_outputs(p),
                  "uniforms" => (p["uniforms"] || {}),
                }
                %w[repeat blend clear drawMode count countUniform type entryPoint drawBuffers conditions viewport].each do |f|
                  rec[f] = p[f] unless p[f].nil?
                end
                passes << rec
                next
              else
                raise "#{version}: missing shader source for #{key}"
              end
            end

            kinput = JSON.generate({ "eid" => eid, "program" => p["program"], "defines" => defines, "glsl" => glsl })
            khash = sha256(kinput)[0, 16]
            unless kernel_store.key?(khash)
              begin
                kernel_store[khash] = compile_stage(eid, p["program"], glsl, defines, tree_dir)
              rescue StandardError => e
                raise "#{version} #{key}: #{e.message}"
              end
            end
            edition_kernels[key] = khash

            rec = {
              "name" => p["name"],
              "program" => p["program"],
              "key" => key,
              "inputs" => (p["inputs"] || {}),
              "outputs" => NoisemakerCpu::Transpiler::Build.pass_outputs(p),
              "uniforms" => (p["uniforms"] || {}),
            }
            %w[repeat blend clear drawMode count countUniform type entryPoint drawBuffers conditions viewport].each do |f|
              rec[f] = p[f] unless p[f].nil?
            end
            passes << rec
          end

          raise "#{version}: no renderable passes for #{eid}" if passes.empty?

          meta_rec = {
            "namespace" => (eff["namespace"] || eid.split("/", 2).first),
            "func" => eff["func"],
            "kind" => NoisemakerCpu::Transpiler::Build.infer_kind(eid, eff["passes"]),
            "domain" => NoisemakerCpu::Transpiler::Build.infer_domain(eid),
            "params" => eff["params"],
            "paramOrder" => (eff["paramOrder"] || eff["params"].keys.sort),
            "textures" => (eff["textures"] || {}),
            "passes" => passes,
          }
          meta_rec["externalTexture"] = eff["externalTexture"] if eff["externalTexture"]
          meta_rec["iterated"] = true if eff["iterated"]
          meta_rec["loopRole"] = "begin" if eid == "render/loopBegin"
          meta_rec["loopRole"] = "end" if eid == "render/loopEnd"
          %w[outputTex outputTex3d outputGeo outputXyz outputVel outputRgba
             cooperatingGroups starter tiling samplingRadius loopLevel paramAliases format version].each do |f|
            meta_rec[f] = eff[f] unless eff[f].nil?
          end

          dhash = sha256(JSON.generate(meta_rec))[0, 16]
          catalog_store[dhash] ||= meta_rec
          edition_effects[eid] = dhash
        end

        editions[version] = {
          "version" => version,
          "revision" => revision,
          "sourceManifestDigest" => manifest_digest,
          "effects" => edition_effects,
          "kernels" => edition_kernels,
        }
      end
    end

    expected_files = {}
    expected_files["editions.json"] = "#{JSON.pretty_generate({ "lineMap" => LINE_MAP, "editions" => editions })}\n"
    expected_files["catalog.json"] = "#{JSON.pretty_generate(catalog_store.sort.to_h)}\n"
    kernel_store.keys.sort.each do |khash|
      expected_files["kernels/#{khash}.rb"] = kernel_store[khash]
    end

    if check_only
      expected_files.each do |rel, expected|
        full = File.join(OUTPUT_DIR, rel)
        raise "missing legacy 1.x artifact: #{rel}" unless File.exist?(full)

        actual = File.binread(full)
        raise "legacy 1.x artifact drift: #{rel}" unless actual == expected.b
      end
      actual_kernels = Dir.glob(File.join(OUTPUT_DIR, "kernels", "*.rb")).map { |p| "kernels/#{File.basename(p)}" }.sort
      expected_kernels = expected_files.keys.select { |k| k.start_with?("kernels/") }.sort
      raise "unexpected legacy 1.x kernel files on disk" unless actual_kernels == expected_kernels

      puts "Verified #{editions.size} immutable legacy 1.x editions " \
           "(#{catalog_store.size} unique definitions, #{kernel_store.size} unique kernels)"
    else
      FileUtils.rm_rf(OUTPUT_DIR)
      expected_files.each do |rel, content|
        full = File.join(OUTPUT_DIR, rel)
        FileUtils.mkdir_p(File.dirname(full))
        File.binwrite(full, content)
      end
      puts "Built #{editions.size} immutable legacy 1.x editions " \
           "(#{catalog_store.size} unique definitions, #{kernel_store.size} unique kernels)"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  check_only = ARGV.include?("--check")
  ref_idx = ARGV.index("--reference")
  ref_repo =
    if ref_idx && ARGV[ref_idx + 1]
      ARGV[ref_idx + 1]
    else
      ENV["NM_REFERENCE_ROOT"] || File.expand_path("../noisemaker-2.x", BuildLegacy1x::PROJECT_ROOT)
    end
  BuildLegacy1x.build(ref_repo, check_only: check_only)
end
