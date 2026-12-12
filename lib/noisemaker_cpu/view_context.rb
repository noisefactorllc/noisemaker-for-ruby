# frozen_string_literal: true

# CPU view/camera context for render passes (noisemaker 2.x `ViewContext`).
#
# Port of noisemaker-for-cpu src/runtime/camera-math.js and
# src/runtime/view-context.js (itself ported from upstream
# shaders/src/scene/camera-contract.js and renderer/view-context.js). It
# supplies the camera globals that 2.x shaders and native render adapters read
# (`viewMatrix`, `projectionMatrix`, `viewPosition`, `viewNear`, `viewFar`,
# `viewTanHalfFov`, `viewOrthoHeight`) for the default program camera.
#
# All matrix stores round through float32, matching the JS Float32Array
# operands. Tiling and the WebGPU clip flip are out of scope: the port renders
# untiled through the WebGL2 clip convention.

module NoisemakerCpu
  module ViewContext
    CAMERA_DEFAULTS = {
      "pos" => [0.0, 0.0, 5.0],
      "target" => [0.0, 0.0, 0.0],
      "up" => [0.0, 1.0, 0.0],
      "fov" => 60.0,
      "height" => 2.0,
      "near" => 0.1,
      "far" => 1000.0
    }.freeze

    def self.f32(x)
      [x.to_f].pack("e").unpack1("e")
    end

    def self.mat4_identity
      Array.new(16) { |i| (i % 5).zero? ? 1.0 : 0.0 }
    end

    # Column-major 4x4 product: out = a * b (JS mat4.multiply order).
    def self.mat4_multiply(a, b)
      out = Array.new(16, 0.0)
      4.times do |col|
        4.times do |row|
          out[col * 4 + row] = f32(
            a[row] * b[col * 4] +
            a[4 + row] * b[col * 4 + 1] +
            a[8 + row] * b[col * 4 + 2] +
            a[12 + row] * b[col * 4 + 3]
          )
        end
      end
      out
    end

    # Gauss-Jordan inverse (JS mat4.invert). Returns nil when singular.
    def self.mat4_invert(a)
      m = Array.new(32, 0.0)
      4.times do |row|
        8.times do |col|
          m[row * 8 + col] = col < 4 ? a[col * 4 + row] : (col - 4 == row ? 1.0 : 0.0)
        end
      end
      4.times do |col|
        pivot = col
        ((col + 1)...4).each do |row|
          pivot = row if m[row * 8 + col].abs > m[pivot * 8 + col].abs
        end
        return nil if m[pivot * 8 + col].zero?

        if pivot != col
          8.times do |j|
            v = m[pivot * 8 + j]
            m[pivot * 8 + j] = m[col * 8 + j]
            m[col * 8 + j] = v
          end
        end
        factor = m[col * 8 + col]
        8.times { |j| m[col * 8 + j] /= factor }
        4.times do |row|
          next if row == col

          scale = m[row * 8 + col]
          8.times { |j| m[row * 8 + j] -= scale * m[col * 8 + j] }
        end
      end
      out = Array.new(16, 0.0)
      4.times do |row|
        4.times do |col|
          out[col * 4 + row] = f32(m[row * 8 + col + 4])
        end
      end
      out
    end

    def self.deg_to_rad(deg)
      deg * Math::PI / 180.0
    end

    def self.perspective(fov_y, aspect, near, far)
      f = 1.0 / Math.tan(fov_y / 2.0)
      out = Array.new(16, 0.0)
      out[0] = f32(f / aspect)
      out[5] = f32(f)
      out[11] = -1.0
      inv = 1.0 / (near - far)
      out[10] = f32((far + near) * inv)
      out[14] = f32(2.0 * far * near * inv)
      out
    end

    def self.orthographic(height, aspect, near, far)
      top = height / 2.0
      right = top * aspect
      out = Array.new(16, 0.0)
      out[0] = f32(1.0 / right)
      out[5] = f32(1.0 / top)
      out[10] = f32(-2.0 / (far - near))
      out[14] = f32(-(far + near) / (far - near))
      out[15] = 1.0
      out
    end

    # js: viewUp() -- resolves a usable up vector for the lookAt matrix.
    def self.view_up(eye, center, up)
      fx = f32(center[0]) - f32(eye[0])
      fy = f32(center[1]) - f32(eye[1])
      fz = f32(center[2]) - f32(eye[2])
      ux = f32(up[0])
      uy = f32(up[1])
      uz = f32(up[2])
      given = ux != 0 || uy != 0 || uz != 0
      uy = 1.0 unless given
      cx = fy * uz - fz * uy
      cy = fz * ux - fx * uz
      cz = fx * uy - fy * ux
      along_up = cx.zero? && cy.zero? && cz.zero? && (fx != 0 || fy != 0 || fz != 0)
      unless along_up
        return given ? [up[0], up[1], up[2]] : [0.0, 1.0, 0.0]
      end

      along_z = ux.zero? && uy.zero?
      [0.0, along_z ? 1.0 : 0.0, along_z ? 0.0 : ((fx * ux + fy * uy + fz * uz).negative? ? -1.0 : 1.0)]
    end

    def self.look_at(eye, center, up)
      resolved_up = view_up(eye, center, up)
      zx = eye[0] - center[0]
      zy = eye[1] - center[1]
      zz = eye[2] - center[2]
      return mat4_identity if zx.abs < 1e-6 && zy.abs < 1e-6 && zz.abs < 1e-6

      n = 1.0 / Math.sqrt(zx * zx + zy * zy + zz * zz)
      zx *= n
      zy *= n
      zz *= n
      xx = resolved_up[1] * zz - resolved_up[2] * zy
      xy = resolved_up[2] * zx - resolved_up[0] * zz
      xz = resolved_up[0] * zy - resolved_up[1] * zx
      n = Math.sqrt(xx * xx + xy * xy + xz * xz)
      n = n.zero? ? 0.0 : 1.0 / n
      xx *= n
      xy *= n
      xz *= n
      yx = zy * xz - zz * xy
      yy = zz * xx - zx * xz
      yz = zx * xy - zy * xx
      n = Math.sqrt(yx * yx + yy * yy + yz * yz)
      n = n.zero? ? 0.0 : 1.0 / n
      yx *= n
      yy *= n
      yz *= n
      out = Array.new(16, 0.0)
      out[0] = f32(xx); out[1] = f32(yx); out[2] = f32(zx); out[3] = 0.0
      out[4] = f32(xy); out[5] = f32(yy); out[6] = f32(zy); out[7] = 0.0
      out[8] = f32(xz); out[9] = f32(yz); out[10] = f32(zz); out[11] = 0.0
      out[12] = f32(-(xx * eye[0] + xy * eye[1] + xz * eye[2]))
      out[13] = f32(-(yx * eye[0] + yy * eye[1] + yz * eye[2]))
      out[14] = f32(-(zx * eye[0] + zy * eye[1] + zz * eye[2]))
      out[15] = 1.0
      out
    end

    # Latched view state for one render: camera matrices plus the scalar
    # globals shaders and native adapters read.
    def self.build(width, height, camera = nil)
      camera ||= CAMERA_DEFAULTS
      aspect = width.to_f / height
      pos = camera["pos"]
      target = camera["target"]
      up = camera["up"]
      fov = camera["fov"].to_f
      near = camera["near"].to_f
      far = camera["far"].to_f
      view_matrix = look_at(pos, target, up)
      projection_matrix = perspective(deg_to_rad(fov), aspect, near, far)
      {
        "viewMatrix" => view_matrix,
        "projectionMatrix" => projection_matrix,
        "viewPosition" => [pos[0].to_f, pos[1].to_f, pos[2].to_f],
        "viewNear" => near,
        "viewFar" => far,
        "viewTanHalfFov" => Math.tan(deg_to_rad(fov) * 0.5),
        "viewOrthoHeight" => camera["height"].to_f,
        "viewAspect" => aspect,
        "viewFov" => fov
      }
    end

    # Merge the camera globals into a uniform hash (JS writeGlobals).
    def self.write_globals(uniforms, width, height, camera = nil)
      globals = build(width, height, camera)
      globals.each { |key, value| uniforms[key] = value }
      uniforms
    end
  end
end
