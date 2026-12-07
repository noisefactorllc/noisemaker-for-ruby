# frozen_string_literal: true

require "json"
require_relative "kernel_cache"

module NoisemakerCpu
  # Immutable, edition-specific 1.x shader supply for `shaders 1`, `shaders 1.0`,
  # and `shaders 1.0.353` pragmas.
  #
  # Loads content-addressed effect definitions and transpiled Ruby kernels from
  # `lib/noisemaker_cpu/legacy_1x/` (built directly from pinned upstream 1.x
  # releases), with zero dependency on the rolling 2.x bundle.
  module Legacy1x
    SHADERS_PRAGMA_RE = /\A1(?:\.(?:0|[1-9][0-9]*)){0,2}\z/.freeze
    THREAD_KEY = :noisemaker_cpu_legacy_1x_edition

    def self.parse_pragma(version)
      unless version.is_a?(String) && SHADERS_PRAGMA_RE.match?(version)
        raise ArgumentError, "Invalid shaders pragma version #{version.inspect}: expected 1, 1.0, or 1.0.353"
      end

      parts = version.split(".")
      precision =
        case parts.length
        when 1 then "major"
        when 2 then "minor"
        else "patch"
        end
      { "version" => version, "precision" => precision, "path_segment" => "/#{version}/" }.freeze
    end

    def self.archive_dir
      ENV["NOISEMAKER_LEGACY_1X_DIR"] || File.join(File.dirname(__FILE__), "legacy_1x")
    end

    def self._deep_copy(obj)
      Marshal.load(Marshal.dump(obj))
    end

    def self._load_archive(dir = archive_dir)
      @archives ||= {}
      return @archives[dir] if @archives.key?(dir)

      editions_doc = JSON.parse(File.read(File.join(dir, "editions.json"), encoding: "UTF-8"))
      catalog_doc = JSON.parse(File.read(File.join(dir, "catalog.json"), encoding: "UTF-8"))
      @archives[dir] = {
        "line_map" => editions_doc.fetch("lineMap"),
        "editions" => editions_doc.fetch("editions"),
        "catalog" => catalog_doc,
        "kernels_dir" => File.join(dir, "kernels"),
      }.freeze
    end

    def self.bundled_releases(dir: archive_dir)
      _load_archive(dir)["line_map"]
    end

    def self.load_bundled_edition(resolved_version, dir: archive_dir)
      @bundled_editions ||= {}
      cache_key = [dir, resolved_version]
      return @bundled_editions[cache_key] if @bundled_editions.key?(cache_key)

      archive = _load_archive(dir)
      spec = archive["editions"][resolved_version]
      return nil unless spec

      catalog = archive["catalog"]
      effects = {}
      spec.fetch("effects").each do |eid, digest|
        rec = catalog[digest]
        raise "missing legacy 1.x catalog entry #{digest} for #{resolved_version} #{eid}" unless rec

        effects[eid] = _deep_copy(rec)
      end

      kernels_dir = archive["kernels_dir"]
      kernel_files = {}
      spec.fetch("kernels").each do |key, digest|
        kernel_files[key] = File.join(kernels_dir, "#{digest}.rb")
      end

      meta = {
        "provenance" => {
          "version" => spec.fetch("version"),
          "revision" => spec.fetch("revision"),
          "sourceManifestDigest" => spec.fetch("sourceManifestDigest"),
        },
        "effects" => effects,
      }

      @bundled_editions[cache_key] = {
        "resolved_version" => spec.fetch("version"),
        "revision" => spec.fetch("revision"),
        "source_manifest_digest" => spec.fetch("sourceManifestDigest"),
        "meta" => meta,
        "effects" => effects,
        "kernel_files" => kernel_files.freeze,
        "kernel_cache" => NoisemakerCpu::KernelCache.new,
      }.freeze
    end

    def self.default_provider
      @default_provider ||= lambda do |version, _parsed|
        line_map = bundled_releases
        resolved_version = line_map[version]
        return nil unless resolved_version

        load_bundled_edition(resolved_version)
      end
    end

    def self.resolve(version, provider: :default)
      parsed = parse_pragma(version)
      active_provider = provider == :default ? default_provider : provider
      return nil if active_provider.nil? || active_provider == false

      supplied =
        if active_provider.respond_to?(:call)
          active_provider.call(version, parsed)
        elsif active_provider.is_a?(Hash)
          active_provider.key?(version) ? active_provider[version] : active_provider["*"]
        end
      return nil unless supplied.is_a?(Hash) && supplied["effects"].is_a?(Hash)

      resolved_version =
        if supplied["resolved_version"].is_a?(String) && !supplied["resolved_version"].empty?
          supplied["resolved_version"]
        else
          version
        end
      meta = supplied["meta"] || { "effects" => supplied["effects"] }
      {
        "requested_version" => version,
        "resolved_version" => resolved_version,
        "revision" => supplied["revision"],
        "source_manifest_digest" => supplied["source_manifest_digest"],
        "precision" => parsed["precision"],
        "meta" => meta,
        "effects" => supplied["effects"],
        "kernel_files" => supplied["kernel_files"],
        "kernels" => supplied["kernels"],
        "kernel_cache" => supplied["kernel_cache"] || NoisemakerCpu::KernelCache.new,
      }.freeze
    end

    def self.current_edition
      Thread.current[THREAD_KEY]
    end

    def self.with_edition(edition)
      previous = Thread.current[THREAD_KEY]
      Thread.current[THREAD_KEY] = edition
      yield
    ensure
      Thread.current[THREAD_KEY] = previous
    end
  end
end
