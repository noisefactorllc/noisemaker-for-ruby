# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/noisemaker_cpu"

class TestOutputRuntime < Minitest::Test
  class RecordingSink
    attr_reader :events

    def initialize(result: true, submit_error: nil, close_error: nil, on_submit: nil)
      @events = []
      @result = result
      @submit_error = submit_error
      @close_error = close_error
      @on_submit = on_submit
    end

    def configure(descriptor)
      @events << [:configure, descriptor.dup]
    end

    def submit(frame, timestamp)
      @events << [:submit, frame, timestamp]
      return @on_submit.call(self, frame, timestamp) if @on_submit
      raise @submit_error if @submit_error

      @result
    end

    def close(options = nil)
      @events << [:close, options]
      raise @close_error if @close_error
    end
  end

  class FakeAdapter
    attr_accessor :create_error, :destroy_error
    attr_reader :slots

    def initialize
      @slots = []
    end

    def create_slot(index, descriptor)
      raise "slot creation failed" if @create_error == index

      slot = { index: index, descriptor: descriptor, ready: false, value: nil, destroys: 0 }
      @slots << slot
      slot
    end

    def begin(slot, value, _timestamp)
      raise "begin failed" if value == :begin_error

      slot[:ready] = false
      slot[:value] = value
    end

    def poll(slot)
      raise "poll failed" if slot[:ready] == :poll_error

      slot[:ready]
    end

    def read(slot)
      raise "read failed" if slot[:ready] == :read_error

      slot[:value]
    end

    def destroy_slot(slot)
      slot[:destroys] += 1
      raise "destroy #{slot[:index]} failed" if @destroy_error == slot[:index]
    end
  end

  def descriptor(width: 1, height: 1, alpha_mode: "straight")
    {
      "width" => width, "height" => height, "format" => "rgba8unorm",
      "colorSpace" => "srgb", "alphaMode" => alpha_mode, "fps" => 60
    }
  end

  def assert_error(pattern, &block)
    error = assert_raises(StandardError, &block)
    assert_match pattern, error.message
    error
  end

  def export_bytes(surface, alpha_mode)
    queue = NoisemakerCpu::FrameExportQueue.new(
      NoisemakerCpu::CpuFrameExportAdapter.new, slots: 2
    )
    received = nil
    queue.configure(descriptor(width: surface.width, height: surface.height, alpha_mode: alpha_mode))
    assert queue.enqueue(surface, 42, ->(frame, _timestamp, _context) { received = frame.data.dup })
    queue.poll
    queue.close
    received
  end

  def test_public_api_exports_output_runtime
    assert_equal NoisemakerCpu::CpuFrameExportAdapter, NoisemakerCpu.const_get(:CpuFrameExportAdapter)
    assert_equal NoisemakerCpu::CpuRenderer, NoisemakerCpu.const_get(:CpuRenderer)
    assert_equal NoisemakerCpu::FrameExportQueue, NoisemakerCpu.const_get(:FrameExportQueue)
    assert_equal NoisemakerCpu::SinkManager, NoisemakerCpu.const_get(:SinkManager)
  end

  def with_viewport_fixture
    original_meta = NoisemakerCpu::Renderer.instance_variable_get(:@meta)
    original_kernel_for = NoisemakerCpu::Renderer.method(:_kernel_for)
    resolution = lambda do |ctx, out|
      res = ctx.uniforms["resolution"]
      out[0, 4] = [res[0], res[1], 0, 1]
    end
    copy = lambda do |ctx, out|
      source = ctx.textures.fetch("input")
      fx, fy = ctx.frag_coord
      x = fx - 0.5
      y = source.height - fy
      base = ((y.to_i * source.width) + x.to_i) * 4
      out[0, 4] = source.data[base, 4]
    end
    fill = lambda do |ctx, out|
      out[0, 4] = [ctx.uniforms["value"], 0, 0, 1]
    end
    meta = {
      "effects" => {
        "filter/viewportScale" => {
          "namespace" => "filter", "func" => "viewportScale", "kind" => "filter",
          "domain" => "viewport-scale", "params" => {}, "paramOrder" => [],
          "textures" => {
            "_scaled" => { "width" => "input", "height" => "input", "format" => "rgba16f" },
            "outputTex" => { "width" => "input", "height" => "input", "format" => "rgba16f" }
          },
          "passes" => [
            {
              "name" => "writeScaled", "key" => "filter/viewportScale:writeScaled",
              "inputs" => {}, "outputs" => { "fragColor" => "_scaled" },
              "viewport" => { "w" => { "scale" => 0.5, "clamp" => { "min" => 8, "max" => 128 } },
                              "h" => { "scale" => 0.25 } }
            },
            {
              "name" => "readBack", "key" => "filter/viewportScale:readBack",
              "inputs" => { "input" => "_scaled" }, "outputs" => { "fragColor" => "outputTex" }
            }
          ]
        },
        # Base fill then a viewport-boxed inset over the same attachment
        "filter/viewportBox" => {
          "namespace" => "filter", "func" => "viewportBox", "kind" => "filter",
          "domain" => "viewport-scale", "params" => {}, "paramOrder" => [],
          "textures" => {
            "outputTex" => { "width" => "input", "height" => "input", "format" => "rgba16f" }
          },
          "passes" => [
            {
              "name" => "base", "key" => "filter/viewportBox:fill",
              "uniforms" => { "value" => 0 }, "inputs" => {}, "outputs" => { "fragColor" => "outputTex" }
            },
            {
              "name" => "inset", "key" => "filter/viewportBox:fill",
              "uniforms" => { "value" => 1 }, "clear" => false,
              "viewport" => { "x" => 0, "y" => 0, "w" => 32, "h" => 32 },
              "inputs" => {}, "outputs" => { "fragColor" => "outputTex" }
            }
          ]
        },
        # A null viewport origin resolves to 0,0 like an omitted one
        "filter/viewportNullOrigin" => {
          "namespace" => "filter", "func" => "viewportNullOrigin", "kind" => "filter",
          "domain" => "viewport-scale", "params" => {}, "paramOrder" => [],
          "textures" => {
            "outputTex" => { "width" => "input", "height" => "input", "format" => "rgba16f" }
          },
          "passes" => [
            {
              "name" => "base", "key" => "filter/viewportNullOrigin:fill",
              "uniforms" => { "value" => 0 }, "inputs" => {}, "outputs" => { "fragColor" => "outputTex" }
            },
            {
              "name" => "inset", "key" => "filter/viewportNullOrigin:fill",
              "uniforms" => { "value" => 1 }, "clear" => false,
              "viewport" => { "x" => nil, "y" => nil, "w" => 16, "h" => 16 },
              "inputs" => {}, "outputs" => { "fragColor" => "outputTex" }
            }
          ]
        }
      }
    }
    kernels = {
      "filter/viewportScale:writeScaled" => { kernel: resolution, uses_derivatives: false },
      "filter/viewportScale:readBack" => { kernel: copy, uses_derivatives: false },
      "filter/viewportBox:fill" => { kernel: fill, uses_derivatives: false },
      "filter/viewportNullOrigin:fill" => { kernel: fill, uses_derivatives: false }
    }
    NoisemakerCpu::Renderer.instance_variable_set(:@meta, meta)
    NoisemakerCpu::Renderer.define_singleton_method(:_kernel_for, ->(key) { kernels.fetch(key) })
    yield
  ensure
    NoisemakerCpu::Renderer.instance_variable_set(:@meta, original_meta)
    NoisemakerCpu::Renderer.define_singleton_method(:_kernel_for, original_kernel_for)
  end

  def assert_pixel_at(surface, x, y, expected, message = nil)
    base = (y * surface.width + x) * 4
    assert_equal expected, surface.data[base, 4], message
  end

  def test_viewport_scale_renders_the_boxed_region_of_the_full_size_destination
    result = with_viewport_fixture do
      NoisemakerCpu::Renderer.render_dsl(
        "search filter\nviewportScale().write(o0)\nrender(o0)",
        width: 64, height: 64
      )
    end
    # Box { w: 32, h: 16 } covers presented rows 48..63, columns 0..31.
    assert_pixel_at(result, 0, 63, [64.0, 64.0, 0, 1], "box bottom-left")
    assert_pixel_at(result, 31, 48, [64.0, 64.0, 0, 1], "box top-right")
    assert_pixel_at(result, 32, 63, [0, 0, 0, 0], "outside box columns")
    assert_pixel_at(result, 0, 47, [0, 0, 0, 0], "outside box rows")

    # Test min clamping: width 8 -> 8 * 0.5 = 4, clamped up to min: 8
    clamped_min = with_viewport_fixture do
      NoisemakerCpu::Renderer.render_dsl(
        "search filter\nviewportScale().write(o0)\nrender(o0)",
        width: 8, height: 8
      )
    end
    assert_pixel_at(clamped_min, 0, 7, [8.0, 8.0, 0, 1], "min-clamped box")
    assert_pixel_at(clamped_min, 0, 5, [0, 0, 0, 0], "outside min-clamped box")

    # Test max clamping: width 512 -> 512 * 0.5 = 256, clamped down to max: 128
    clamped_max = with_viewport_fixture do
      NoisemakerCpu::Renderer.render_dsl(
        "search filter\nviewportScale().write(o0)\nrender(o0)",
        width: 512, height: 512
      )
    end
    assert_pixel_at(clamped_max, 0, 511, [512.0, 512.0, 0, 1], "max-clamped box")
    assert_pixel_at(clamped_max, 128, 511, [0, 0, 0, 0], "outside max-clamped box")
  end

  def test_a_viewport_boxed_pass_renders_the_full_frame_and_keeps_the_base_content_outside_the_box
    result = with_viewport_fixture do
      NoisemakerCpu::Renderer.render_dsl(
        "search filter\nviewportBox().write(o0)\nrender(o0)",
        width: 64, height: 64
      )
    end
    assert_equal 64, result.width
    assert_equal 64, result.height
    # Bottom-of-presented-image convention: authored y=0 addresses the bottom row,
    # so the box { x: 0, y: 0, w: 32, h: 32 } covers presented rows 32..63.
    assert_pixel_at(result, 0, 63, [1, 0, 0, 1], "inset bottom-left")
    assert_pixel_at(result, 31, 32, [1, 0, 0, 1], "inset top-left")
    assert_pixel_at(result, 0, 0, [0, 0, 0, 1], "base top-left")
    assert_pixel_at(result, 31, 31, [0, 0, 0, 1], "base above box")
    assert_pixel_at(result, 63, 63, [0, 0, 0, 1], "base right of box")
  end

  def test_a_null_viewport_origin_resolves_to_0_0
    result = with_viewport_fixture do
      NoisemakerCpu::Renderer.render_dsl(
        "search filter\nviewportNullOrigin().write(o0)\nrender(o0)",
        width: 64, height: 64
      )
    end
    # Box { x: 0, y: 0, w: 16, h: 16 } covers presented rows 48..63, columns 0..15.
    assert_pixel_at(result, 0, 63, [1, 0, 0, 1], "inset bottom-left")
    assert_pixel_at(result, 15, 48, [1, 0, 0, 1], "inset top-right")
    assert_pixel_at(result, 16, 63, [0, 0, 0, 1], "base right of box")
    assert_pixel_at(result, 0, 47, [0, 0, 0, 1], "base above box")
    assert_pixel_at(result, 0, 0, [0, 0, 0, 1], "base top-left")
  end

  def test_a_null_viewport_dimension_is_rejected_like_the_source
    pass = { "viewport" => { "x" => nil, "y" => nil, "w" => nil, "h" => 16 } }
    error = assert_raises(StandardError) do
      NoisemakerCpu::Renderer._pass_viewport_box(pass, {}, 64, 64, 64, 64)
    end
    assert_match(/unsupported canonical texture dimension/, error.message)
  end

  def test_restore_pass_backdrop_clears_a_pass_that_declares_clear_and_otherwise_restores_the_previous_attachment
    previous = NoisemakerCpu::Surface.new(2, 2)
    previous.data.fill(0.5)

    # A `clear` pass matches upstream's colour loadOp: the attachment starts
    # transparent black even when a previous attachment of the same shape exists.
    cleared = NoisemakerCpu::Surface.new(2, 2)
    cleared.data.fill(0.25)
    NoisemakerCpu::Renderer._restore_pass_backdrop({ "clear" => true }, cleared, previous)
    assert_equal Array.new(16, 0.0), cleared.data

    # Without `clear` the previous contents accumulate across iterations.
    restored = NoisemakerCpu::Surface.new(2, 2)
    NoisemakerCpu::Renderer._restore_pass_backdrop({}, restored, previous)
    assert_equal previous.data, restored.data

    # A previous attachment of a different shape restores as a clear, as before.
    mismatch = NoisemakerCpu::Surface.new(2, 1)
    mismatch.data.fill(0.75)
    NoisemakerCpu::Renderer._restore_pass_backdrop({}, mismatch, previous)
    assert_equal Array.new(8, 0.0), mismatch.data
  end

  def test_destination_reuses_a_bound_output_at_its_own_size_regardless_of_an_authored_viewport
    definition = {
      "id" => "test/effect",
      "textures" => { "state" => { "width" => 8, "height" => 8, "format" => "rgba16f" } }
    }
    bound = NoisemakerCpu::Surface.new(8, 8)
    bound.format = "rgba32f"
    resources = { "state" => NoisemakerCpu::Renderer::TextureBinding.new(bound) }

    reused = NoisemakerCpu::Renderer._destination(
      definition, "state", {}, 16, 16,
      pass: { "viewport" => { "w" => 3, "h" => 2 } }, resources: resources
    )
    assert_equal 8, reused.width
    assert_equal 8, reused.height
    assert_equal "rgba32f", reused.format

    plain = NoisemakerCpu::Renderer._destination(definition, "state", {}, 16, 16, pass: nil, resources: resources)
    assert_equal 8, plain.width
    assert_equal 8, plain.height
    assert_equal "rgba32f", plain.format
  end

  def test_sink_manager_configures_current_and_later_sinks
    first = RecordingSink.new
    later = RecordingSink.new
    manager = NoisemakerCpu::SinkManager.new
    sink_descriptor = { "width" => 2, "height" => 3 }

    manager.add(first)
    manager.configure(sink_descriptor)
    manager.add(later)

    assert_equal [[:configure, sink_descriptor]], first.events
    assert_equal [[:configure, sink_descriptor]], later.events
    assert_error(/already registered/) { manager.add(later) }
  end

  def test_sink_manager_counts_exact_outcomes_and_isolates_failures
    reported = []
    manager = NoisemakerCpu::SinkManager.new(on_error: lambda do |error, sink|
      reported << [error.message, sink]
      raise "reporter failed"
    end)
    accepted = RecordingSink.new(result: true)
    dropped = RecordingSink.new(result: false)
    ignored = RecordingSink.new(result: 1)
    failed = RecordingSink.new(submit_error: RuntimeError.new("sink failed"))
    later = RecordingSink.new(result: true)
    [accepted, dropped, ignored, failed, later].each { |sink| manager.add(sink) }

    manager.submit(NoisemakerCpu::Surface.new(1, 1), 10)

    assert_equal({ accepted: 1, dropped: 0, failed: 0 }, manager.stats[accepted])
    assert_equal({ accepted: 0, dropped: 1, failed: 0 }, manager.stats[dropped])
    assert_equal({ accepted: 0, dropped: 0, failed: 0 }, manager.stats[ignored])
    assert_equal({ accepted: 0, dropped: 0, failed: 1 }, manager.stats[failed])
    assert_equal({ accepted: 1, dropped: 0, failed: 0 }, manager.stats[later])
    assert_equal [["sink failed", failed]], reported
  end

  def test_sink_manager_supports_reentrant_removal_and_terminal_close
    manager = NoisemakerCpu::SinkManager.new
    self_removing = nil
    self_removing = RecordingSink.new(on_submit: lambda do |_sink, _frame, _timestamp|
      manager.remove(self_removing)
      true
    end)
    later = RecordingSink.new
    manager.add(self_removing)
    manager.add(later)
    manager.submit(NoisemakerCpu::Surface.new(1, 1), 20)

    assert_equal %i[submit close], self_removing.events.map(&:first)
    assert_equal [:submit], later.events.map(&:first)
    refute manager.stats.key?(self_removing)

    first = RecordingSink.new(close_error: RuntimeError.new("first close failed"))
    second = RecordingSink.new
    closing = NoisemakerCpu::SinkManager.new
    closing.add(first)
    closing.add(second)
    retained_stats = closing.stats
    error = assert_raises(RuntimeError) { closing.close({ "backendLost" => true }) }
    assert_match(/first close failed/, error.message)
    assert_same retained_stats, closing.stats
    assert_empty retained_stats
    assert_equal [:close], second.events.map(&:first)
    closing.close
    assert_error(/closed/) { closing.add(RecordingSink.new) }
  end

  def test_sink_manager_should_defer_render_reports_sink_deferral_handles_exceptions_and_honors_removal
    reported = []
    manager = NoisemakerCpu::SinkManager.new(on_error: lambda do |error, sink|
      reported << [error.message, sink]
    end)

    defer_val = false
    deferring_sink = Object.new
    deferring_sink.define_singleton_method(:configure) { |_descriptor| }
    deferring_sink.define_singleton_method(:submit) { |_frame, _timestamp| true }
    deferring_sink.define_singleton_method(:close) { |*_args| }
    deferring_sink.define_singleton_method(:defer_render) { defer_val }

    regular_sink = RecordingSink.new

    throwing_sink = Object.new
    throwing_sink.define_singleton_method(:configure) { |_descriptor| }
    throwing_sink.define_singleton_method(:submit) { |_frame, _timestamp| true }
    throwing_sink.define_singleton_method(:close) { |*_args| }
    throwing_sink.define_singleton_method(:defer_render) { raise "defer failed" }

    refute manager.should_defer_render
    refute manager.shouldDeferRender

    manager.add(regular_sink)
    refute manager.should_defer_render

    unregister = manager.add(deferring_sink)
    refute manager.should_defer_render

    # Non-boolean truthy values must not trigger deferral (strict boolean true required)
    defer_val = 1
    refute manager.should_defer_render
    defer_val = "yes"
    refute manager.should_defer_render

    defer_val = true
    assert manager.should_defer_render
    assert manager.shouldDeferRender

    defer_val = false
    manager.add(throwing_sink)
    # Throwing sink does not cause should_defer_render to throw or defer; reported via on_error
    refute manager.should_defer_render
    assert_equal 1, reported.length
    assert_equal "defer failed", reported[0][0]
    assert_same throwing_sink, reported[0][1]
    assert_equal 1, manager.stats[throwing_sink][:failed]

    defer_val = true
    assert manager.should_defer_render

    unregister.call
    refute manager.should_defer_render

    manager.close
    refute manager.should_defer_render
  end

  def test_sink_manager_should_defer_render_supports_camel_case
    manager = NoisemakerCpu::SinkManager.new
    defer_val = true
    sink = Object.new
    sink.define_singleton_method(:configure) { |_descriptor| }
    sink.define_singleton_method(:submit) { |_frame, _timestamp| true }
    sink.define_singleton_method(:close) { |*_args| }
    sink.define_singleton_method(:deferRender) { defer_val }

    manager.add(sink)
    assert manager.should_defer_render
    assert manager.shouldDeferRender
    defer_val = false
    refute manager.should_defer_render
  end

  def test_cpu_renderer_delegates_should_defer_render
    renderer = NoisemakerCpu::CpuRenderer.new
    refute renderer.should_defer_render
    refute renderer.shouldDeferRender

    defer_val = false
    sink = Object.new
    sink.define_singleton_method(:configure) { |_descriptor| }
    sink.define_singleton_method(:submit) { |_frame, _timestamp| true }
    sink.define_singleton_method(:close) { |*_args| }
    sink.define_singleton_method(:defer_render) { defer_val }

    remove = renderer.add_sink(sink)
    refute renderer.should_defer_render

    defer_val = true
    assert renderer.should_defer_render
    assert renderer.shouldDeferRender

    remove.call
    refute renderer.should_defer_render
  end

  def test_frame_export_queue_enforces_bounds_backpressure_context_and_reuse
    assert_error(/adapter/) { NoisemakerCpu::FrameExportQueue.new(Object.new) }
    assert_error(/2 through 8/) { NoisemakerCpu::FrameExportQueue.new(FakeAdapter.new, slots: 1) }
    assert_error(/2 through 8/) { NoisemakerCpu::FrameExportQueue.new(FakeAdapter.new, slots: 2.0) }

    adapter = FakeAdapter.new
    queue = NoisemakerCpu::FrameExportQueue.new(adapter, slots: 2)
    completed = []
    context = { sequence: 7 }
    queue.configure({ "width" => 1, "height" => 1 })
    assert queue.enqueue("one", 10, ->(*args) { completed << args }, context)
    assert queue.enqueue("two", 20, ->(*) {})
    refute queue.enqueue("overflow", 30, ->(*) {})
    adapter.slots[1][:ready] = true
    queue.poll

    assert_empty completed
    adapter.slots[0][:ready] = true
    queue.poll
    assert_equal [["one", 10, context]], completed
    assert queue.enqueue("replacement", 40, ->(*) {})
    assert_equal({ accepted: 3, dropped: 1, completed: 2, failed: 0 }, queue.stats)
  end

  def test_frame_export_queue_isolates_failures_and_requires_boolean_poll_results
    errors = []
    adapter = FakeAdapter.new
    queue = NoisemakerCpu::FrameExportQueue.new(
      adapter, slots: 2, on_error: ->(error) { errors << error.message }
    )
    queue.configure({ "width" => 1, "height" => 1 })
    refute queue.enqueue(:begin_error, 1, ->(*) {})
    assert queue.enqueue("invalid poll", 2, ->(*) { flunk "invalid poll invoked callback" })
    adapter.slots[0][:ready] = 1
    queue.poll
    assert queue.enqueue("callback", 3, ->(*) { raise "callback failed" })
    adapter.slots[0][:ready] = true
    queue.poll

    assert_equal ["begin failed", "Frame export adapter poll must return a boolean", "callback failed"], errors
    assert queue.available?
    assert_equal({ accepted: 2, dropped: 0, completed: 0, failed: 3 }, queue.stats)
  end

  def test_frame_export_queue_rolls_back_and_closes_every_slot
    failing = FakeAdapter.new
    failing.create_error = 1
    queue = NoisemakerCpu::FrameExportQueue.new(failing, slots: 2)
    assert_error(/slot creation failed/) { queue.configure({ "width" => 1, "height" => 1 }) }
    assert_equal [1], failing.slots.map { |slot| slot[:destroys] }
    refute queue.available?

    adapter = FakeAdapter.new
    closing = NoisemakerCpu::FrameExportQueue.new(adapter, slots: 2)
    closing.configure({ "width" => 1, "height" => 1 })
    adapter.destroy_error = 0
    assert_error(/destroy 0 failed/) { closing.close }
    assert_equal [1, 1], adapter.slots.map { |slot| slot[:destroys] }
    closing.close
    refute closing.enqueue("late", 0, ->(*) {})

    lost_adapter = FakeAdapter.new
    lost = NoisemakerCpu::FrameExportQueue.new(lost_adapter, slots: 2)
    lost.configure({ "width" => 1, "height" => 1 })
    lost.close(backend_lost: true)
    assert_equal [0, 0], lost_adapter.slots.map { |slot| slot[:destroys] }

    non_boolean_adapter = FakeAdapter.new
    non_boolean = NoisemakerCpu::FrameExportQueue.new(non_boolean_adapter, slots: 2)
    non_boolean.configure({ "width" => 1, "height" => 1 })
    non_boolean.close(backend_lost: :false)
    assert_equal [1, 1], non_boolean_adapter.slots.map { |slot| slot[:destroys] }
  end

  def test_cpu_frame_export_preserves_rows_storage_identity_and_alpha_modes
    surface = NoisemakerCpu::Surface.new(1, 2, [1, 0, 0.5, 1, 0, 0.25, 1, 1])
    queue = NoisemakerCpu::FrameExportQueue.new(NoisemakerCpu::CpuFrameExportAdapter.new, slots: 2)
    frames = []
    queue.configure(descriptor(width: 1, height: 2))
    assert queue.enqueue(surface, 42, ->(frame, *) { frames << [frame, frame.data.dup] })
    surface.clear([0, 1, 0, 1])
    queue.poll
    first_frame = frames[0][0]
    first_data = first_frame.data
    assert queue.enqueue(surface, 43, ->(frame, *) { frames << [frame, frame.data.dup] })
    queue.poll

    assert_equal [255, 0, 128, 255, 0, 64, 255, 255], frames[0][1].bytes
    assert_equal [0, 255, 0, 255] * 2, frames[1][1].bytes
    assert_same first_frame, frames[1][0]
    assert_same first_data, frames[1][0].data

    alpha = NoisemakerCpu::Surface.new(1, 2, [2, 0.002, 0.5, 0.25, -1, 0.5, 1.5, 0.5])
    assert_equal [255, 1, 128, 64, 0, 128, 255, 128], export_bytes(alpha, "straight").bytes
    assert_equal [255, 1, 128, 255, 0, 128, 255, 255], export_bytes(alpha, "opaque").bytes
    assert_equal [128, 0, 32, 64, 0, 64, 191, 128], export_bytes(alpha, "premultiplied").bytes
  end

  def test_cpu_frame_export_writes_directly_into_preallocated_storage
    surface = NoisemakerCpu::Surface.new(2, 1, [1, 0, 0.5, 1, 0, 0.25, 1, 1])
    adapter = NoisemakerCpu::CpuFrameExportAdapter.new
    slot = adapter.create_slot(0, descriptor(width: 2))
    packed_frame_arrays = []
    original_pack = Array.instance_method(:pack)
    Array.define_method(:pack) do |*args|
      packed_frame_arrays << length if length == surface.data.length
      original_pack.bind_call(self, *args)
    end
    begin
      adapter.begin(slot, surface, 0)
    ensure
      Array.define_method(:pack, original_pack)
    end

    assert_empty packed_frame_arrays
    assert_equal [255, 0, 128, 255, 0, 64, 255, 255], slot.data.bytes
  end

  def test_cpu_frame_export_rejects_invalid_descriptors_and_extent_mismatch
    adapter = NoisemakerCpu::CpuFrameExportAdapter.new
    assert_error(/positive integer/) do
      adapter.create_slot(0, descriptor(width: 9_007_199_254_740_992))
    end
    assert_error(/16,777,216 pixel limit/) do
      adapter.create_slot(0, descriptor(width: 16_777_217))
    end

    errors = []
    queue = NoisemakerCpu::FrameExportQueue.new(
      adapter, slots: 2, on_error: ->(error) { errors << error.message }
    )
    queue.configure(descriptor(width: 2))
    refute queue.enqueue(NoisemakerCpu::Surface.new(1, 1), 0, ->(*) {})
    assert_match(/source extent 1x1 does not match configured extent 2x1/, errors[0])
    assert_equal({ accepted: 0, dropped: 0, completed: 0, failed: 1 }, queue.stats)
    assert queue.available?
  end

  def test_cpu_frame_export_adapter_direct_lifecycle_and_alpha_modes
    adapter = NoisemakerCpu::CpuFrameExportAdapter.new
    slot = adapter.create_slot(
      0,
      {
        "width" => 2,
        "height" => 1,
        "format" => "rgba8unorm",
        "colorSpace" => "srgb",
        "alphaMode" => "straight",
        "fps" => 30
      }
    )
    assert_equal 0, slot.index
    refute slot.ready
    refute adapter.poll(slot)

    frame = NoisemakerCpu::Surface.new(2, 1, [0.5, 0.2, 0.8, 1.0, 0.0, 1.0, 0.0, 0.5])
    adapter.begin(slot, frame)
    assert adapter.poll(slot)

    read_frame = adapter.read(slot)
    assert_equal 2, read_frame.width
    assert_equal 1, read_frame.height
    assert_equal [128, 51, 204, 255, 0, 255, 0, 128], read_frame.data.bytes
    refute adapter.poll(slot)

    opaque_slot = adapter.create_slot(
      1,
      {
        "width" => 1,
        "height" => 1,
        "format" => "rgba8unorm",
        "colorSpace" => "srgb",
        "alphaMode" => "opaque",
        "fps" => 30
      }
    )
    adapter.begin(opaque_slot, NoisemakerCpu::Surface.new(1, 1, [0.25, 0.5, 0.75, 0.1]))
    assert_equal [64, 128, 191, 255], adapter.read(opaque_slot).data.bytes

    premul_slot = adapter.create_slot(
      2,
      {
        "width" => 1,
        "height" => 1,
        "format" => "rgba8unorm",
        "colorSpace" => "srgb",
        "alphaMode" => "premultiplied",
        "fps" => 30
      }
    )
    adapter.begin(premul_slot, NoisemakerCpu::Surface.new(1, 1, [0.5, 1.0, 0.25, 0.5]))
    assert_equal [64, 128, 32, 128], adapter.read(premul_slot).data.bytes

    adapter.destroy_slot(slot)
    assert_error(/not usable/) { adapter.begin(slot, frame) }
    assert_error(/not usable/) { adapter.poll(slot) }
    assert_error(/not usable/) { adapter.read(slot) }

    adapter.destroy_slot(opaque_slot)
    assert_error(/not usable/) { adapter.poll(opaque_slot) }

    adapter.destroy_slot(premul_slot)
    assert_error(/not usable/) { adapter.poll(premul_slot) }
  end

  def test_frame_export_queue_handles_reentrant_close_during_configure_while_preserving_backend_lost_semantics
    events = []
    queue = nil
    adapter = Object.new
    adapter.define_singleton_method(:create_slot) do |index, _descriptor|
      events << [:create, index]
      queue.close
      { index: index }
    end
    adapter.define_singleton_method(:begin) { |*| }
    adapter.define_singleton_method(:poll) { |_slot| false }
    adapter.define_singleton_method(:read) { |_slot| nil }
    adapter.define_singleton_method(:destroy_slot) { |slot| events << [:destroy, slot[:index]] }
    queue = NoisemakerCpu::FrameExportQueue.new(adapter, slots: 2)
    queue.configure({ "width" => 4, "height" => 4 })
    assert_equal [[:create, 0], [:destroy, 0]], events
    assert_nil queue.instance_variable_get(:@adapter)
    refute queue.available?

    lost_events = []
    lost_queue = nil
    lost_adapter = Object.new
    lost_adapter.define_singleton_method(:create_slot) do |index, _descriptor|
      lost_events << [:create, index]
      lost_queue.close(backend_lost: true) if index == 1
      { index: index }
    end
    lost_adapter.define_singleton_method(:begin) { |*| }
    lost_adapter.define_singleton_method(:poll) { |_slot| false }
    lost_adapter.define_singleton_method(:read) { |_slot| nil }
    lost_adapter.define_singleton_method(:destroy_slot) { |slot| lost_events << [:destroy, slot[:index]] }
    lost_queue = NoisemakerCpu::FrameExportQueue.new(lost_adapter, slots: 2)
    lost_queue.configure({ "width" => 4, "height" => 4 })
    assert_equal [[:create, 0], [:create, 1]], lost_events
    assert_nil lost_queue.instance_variable_get(:@adapter)
    refute lost_queue.available?

    reconf_events = []
    reconf_queue = nil
    reconf_adapter = Object.new
    reconf_adapter.define_singleton_method(:create_slot) do |index, descriptor|
      reconf_events << [:create, index, descriptor["width"]]
      { index: index }
    end
    reconf_adapter.define_singleton_method(:begin) { |*| }
    reconf_adapter.define_singleton_method(:poll) { |_slot| false }
    reconf_adapter.define_singleton_method(:read) { |_slot| nil }
    reconf_adapter.define_singleton_method(:destroy_slot) do |slot|
      reconf_events << [:destroy, slot[:index]]
      reconf_queue.close
    end
    reconf_queue = NoisemakerCpu::FrameExportQueue.new(reconf_adapter, slots: 2)
    reconf_queue.configure({ "width" => 4, "height" => 4 })
    reconf_queue.configure({ "width" => 8, "height" => 8 })
    assert_equal [[:create, 0, 4], [:create, 1, 4], [:destroy, 0], [:destroy, 1]], reconf_events
    assert_nil reconf_queue.instance_variable_get(:@adapter)
    refute reconf_queue.available?
  end

  def test_frame_export_queue_handles_reentrant_close_during_enqueue_and_poll
    errors = []
    queue = nil
    adapter = Object.new
    adapter.define_singleton_method(:create_slot) { |index, _descriptor| { index: index } }
    adapter.define_singleton_method(:begin) { |*| queue.close }
    adapter.define_singleton_method(:poll) { |_slot| false }
    adapter.define_singleton_method(:read) { |_slot| nil }
    adapter.define_singleton_method(:destroy_slot) { |_slot| }
    queue = NoisemakerCpu::FrameExportQueue.new(adapter, slots: 2, on_error: ->(error) { errors << error })
    queue.configure({ "width" => 4, "height" => 4 })
    refute queue.enqueue("f", 1, ->(*) {})
    assert_equal({ accepted: 0, dropped: 0, completed: 0, failed: 0 }, queue.stats)
    assert_empty errors

    throwing_errors = []
    throwing_queue = nil
    throwing_adapter = Object.new
    throwing_adapter.define_singleton_method(:create_slot) { |index, _descriptor| { index: index } }
    throwing_adapter.define_singleton_method(:begin) do |*|
      throwing_queue.close
      raise "begin after close"
    end
    throwing_adapter.define_singleton_method(:poll) { |_slot| false }
    throwing_adapter.define_singleton_method(:read) { |_slot| nil }
    throwing_adapter.define_singleton_method(:destroy_slot) { |_slot| }
    throwing_queue = NoisemakerCpu::FrameExportQueue.new(
      throwing_adapter, slots: 2, on_error: ->(error) { throwing_errors << error }
    )
    throwing_queue.configure({ "width" => 4, "height" => 4 })
    refute throwing_queue.enqueue("f", 2, ->(*) {})
    assert_equal({ accepted: 0, dropped: 0, completed: 0, failed: 0 }, throwing_queue.stats)
    assert_empty throwing_errors

    poll_errors = []
    reads = 0
    poll_queue = nil
    poll_adapter = Object.new
    poll_adapter.define_singleton_method(:create_slot) { |index, _descriptor| { index: index } }
    poll_adapter.define_singleton_method(:begin) { |*| }
    poll_adapter.define_singleton_method(:poll) { |_slot| poll_queue.close; true }
    poll_adapter.define_singleton_method(:read) { |_slot| reads += 1; "frame" }
    poll_adapter.define_singleton_method(:destroy_slot) { |_slot| }
    poll_queue = NoisemakerCpu::FrameExportQueue.new(
      poll_adapter, slots: 2, on_error: ->(error) { poll_errors << error }
    )
    poll_queue.configure({ "width" => 4, "height" => 4 })
    assert poll_queue.enqueue("f", 1, ->(*) {})
    poll_queue.poll
    assert_equal 0, reads
    assert_empty poll_errors
    assert_equal({ accepted: 1, dropped: 0, completed: 0, failed: 0 }, poll_queue.stats)

    read_errors = []
    delivered = []
    read_queue = nil
    read_adapter = Object.new
    read_adapter.define_singleton_method(:create_slot) { |index, _descriptor| { index: index } }
    read_adapter.define_singleton_method(:begin) { |*| }
    read_adapter.define_singleton_method(:poll) { |_slot| true }
    read_adapter.define_singleton_method(:read) { |_slot| read_queue.close; "frame" }
    read_adapter.define_singleton_method(:destroy_slot) { |_slot| }
    read_queue = NoisemakerCpu::FrameExportQueue.new(
      read_adapter, slots: 2, on_error: ->(error) { read_errors << error }
    )
    read_queue.configure({ "width" => 4, "height" => 4 })
    assert read_queue.enqueue("f", 1, ->(frame, *) { delivered << frame })
    read_queue.poll
    assert_empty delivered
    assert_empty read_errors
    assert_equal({ accepted: 1, dropped: 0, completed: 0, failed: 0 }, read_queue.stats)

    cb_adapter = FakeAdapter.new
    cb_queue = NoisemakerCpu::FrameExportQueue.new(cb_adapter, slots: 2)
    cb_delivered = []
    cb_queue.configure({ "width" => 4, "height" => 4 })
    cb_queue.enqueue("first", 1, ->(frame, *) {
      cb_delivered << frame
      cb_queue.close
    })
    cb_queue.enqueue("second", 2, ->(frame, *) { cb_delivered << frame })
    cb_adapter.slots[0][:ready] = true
    cb_adapter.slots[1][:ready] = true
    cb_queue.poll
    assert_equal ["first"], cb_delivered
    assert_equal({ accepted: 2, dropped: 0, completed: 1, failed: 0 }, cb_queue.stats)

    [false, true].each do |backend_lost|
      raise_errors = []
      raise_adapter = FakeAdapter.new
      raise_queue = nil
      raise_queue = NoisemakerCpu::FrameExportQueue.new(
        raise_adapter, slots: 2, on_error: ->(error) { raise_errors << error }
      )
      raise_queue.configure({ "width" => 4, "height" => 4 })
      raise_queue.enqueue("first", 1, ->(*) {
        raise_queue.close(backend_lost: backend_lost)
        raise "callback failed after close"
      })
      raise_queue.enqueue("second", 2, ->(*) {})
      raise_adapter.slots[0][:ready] = true
      raise_adapter.slots[1][:ready] = true
      raise_queue.poll
      assert_empty raise_errors
      assert_equal({ accepted: 2, dropped: 0, completed: 0, failed: 0 }, raise_queue.stats)
    end
  end

  def test_cpu_renderer_configures_sinks_submits_successes_and_validates_first
    renderer = NoisemakerCpu::CpuRenderer.new
    sink = RecordingSink.new
    renderer.add_sink(sink)
    source = "search synth\nsolid(color: [0.2, 0.4, 0.6]).write(o0)\nrender(o0)"

    first = renderer.render(source, width: 2, height: 1, presentation_timestamp: 100)
    second = renderer.render(source, width: 2, height: 1, presentation_timestamp: 200)
    third = renderer.render(source, width: 3, height: 1, presentation_timestamp: 300)
    assert_equal %i[configure submit submit configure submit], sink.events.map(&:first)
    assert_same first, sink.events[1][1]
    assert_same second, sink.events[2][1]
    assert_same third, sink.events[4][1]
    assert_equal({ accepted: 3, dropped: 0, failed: 0 }, renderer.sink_manager.stats[sink])
    assert_instance_of NoisemakerCpu::FrameExportQueue, renderer.create_frame_export_queue(slots: 2)

    invalid = NoisemakerCpu::CpuRenderer.new
    untouched = RecordingSink.new
    invalid.add_sink(untouched)
    [
      [{ width: 0 }, /width must be a positive integer/],
      [{ height: 0 }, /height must be a positive integer/],
      [{ seed: 1.5 }, /seed must be an integer/],
      [{ time: Float::NAN }, /time must be finite/]
    ].each do |options, pattern|
      assert_error(pattern) { invalid.render(source, **options) }
    end
    assert_empty untouched.events
  end

  def test_cpu_renderer_passes_each_sink_its_own_isolated_errors
    renderer = NoisemakerCpu::CpuRenderer.new
    configure_error = RuntimeError.new("configure failed")
    defer_error = RuntimeError.new("defer probe failed")
    submit_error = RuntimeError.new("submit failed")
    reported = []
    failing = false
    failed = Object.new
    failed.define_singleton_method(:configure) { |_descriptor| raise configure_error if failing }
    failed.define_singleton_method(:defer_render) { raise defer_error if failing; false }
    failed.define_singleton_method(:submit) { |_frame, _timestamp| raise submit_error if failing; true }
    failed.define_singleton_method(:close) { |*| }
    failed.define_singleton_method(:on_error) { |error| reported << [:failed, error] }
    # A sink without on_error fails exactly as before: counted and isolated.
    silent = Object.new
    silent.define_singleton_method(:configure) { |_descriptor| raise "silent configure failed" if failing }
    silent.define_singleton_method(:submit) { |_frame, _timestamp| raise "silent submit failed" if failing; true }
    silent.define_singleton_method(:close) { |*| }
    # A sink whose reporter throws does not stop the render or the frame.
    reporter_calls = 0
    throwing_reporter = Object.new
    throwing_reporter.define_singleton_method(:configure) { |_descriptor| raise "configure failed again" }
    throwing_reporter.define_singleton_method(:submit) { |_frame, _timestamp| true }
    throwing_reporter.define_singleton_method(:close) { |*| }
    throwing_reporter.define_singleton_method(:onError) do |_error|
      reporter_calls += 1
      raise "reporter failed"
    end
    # A sink that does not fail sees the same calls and no report.
    healthy_calls = []
    healthy = Object.new
    healthy.define_singleton_method(:configure) do |descriptor|
      healthy_calls << [:configure, descriptor["width"], descriptor["height"]]
    end
    healthy.define_singleton_method(:defer_render) { healthy_calls << [:defer_render]; false }
    healthy.define_singleton_method(:submit) do |_frame, timestamp|
      healthy_calls << [:submit, timestamp]
      true
    end
    healthy.define_singleton_method(:close) { |*| }
    healthy.define_singleton_method(:on_error) { |error| reported << [:healthy, error] }
    renderer.add_sink(failed)
    renderer.add_sink(silent)
    renderer.add_sink(throwing_reporter)
    renderer.add_sink(healthy)
    failing = true

    frame = renderer.render(
      "search synth\nsolid(color: [0.2, 0.4, 0.6]).write(o0)\nrender(o0)",
      width: 2, height: 1, presentation_timestamp: 7
    )
    deferred = renderer.should_defer_render

    refute deferred
    assert_equal [[:failed, configure_error], [:failed, submit_error], [:failed, defer_error]], reported
    assert_equal 1, reporter_calls
    assert_equal [[:configure, 2, 1], [:submit, 7], [:defer_render]], healthy_calls
    assert_equal({ accepted: 0, dropped: 0, failed: 3 }, renderer.sink_manager.stats[failed])
    assert_equal({ accepted: 0, dropped: 0, failed: 2 }, renderer.sink_manager.stats[silent])
    assert_equal({ accepted: 1, dropped: 0, failed: 1 }, renderer.sink_manager.stats[throwing_reporter])
    assert_equal({ accepted: 1, dropped: 0, failed: 0 }, renderer.sink_manager.stats[healthy])
    assert_equal 2, frame.width
    assert_equal 1, frame.height
  end

  def test_cpu_renderer_does_not_submit_failures_and_disposal_is_idempotent
    renderer = NoisemakerCpu::CpuRenderer.new
    sink = RecordingSink.new
    renderer.add_sink(sink)
    assert_error(/has not been written/) do
      renderer.render("search filter\nread(o4).invert().write(o0)\nrender(o0)", width: 1, height: 1)
    end
    assert_equal [:configure], sink.events.map(&:first)
    renderer.dispose
    renderer.dispose
    assert_equal %i[configure close], sink.events.map(&:first)
    assert_error(/closed/) { renderer.add_sink(RecordingSink.new) }
  end
end
