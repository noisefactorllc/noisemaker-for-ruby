# frozen_string_literal: true

# CSL/GLSL CPU runtime -- the vector-math core that transpiled kernels call.
#
# Faithful port of the (parity-proven) Perl runtime
# (lib/Math/Fractal/Noisemaker/Runtime.pm), itself a port of noisemaker-cpu
# src/csl/runtime.js + glsl-runtime.js semantics. The float model that
# follows the reference storage boundaries:
#
# - Scalars are Ruby Floats (float64). Scalar arithmetic accumulates raw f64,
#   rounded to float32 only at boundaries.
# - Vectors are plain Ruby Arrays. binary/unary DEFER float32 rounding (raw
#   f64 element math), and every consumption boundary -- swizzle, dot,
#   component_wise, assign_swizzle, texture, construct, the output stage --
#   snaps to f32. This mirrors JS, which evaluates a whole component
#   expression in float64 and rounds once when storing into a Float32Array.
#   Per-op rounding double-rounds and accumulates sub-ULP error (the bug
#   that broke wormhole in the Python port until fixed).
# - Integer vectors are Arrays of the IVec subclass so int-ness survives
#   swizzles and copies (uvec hash seeds keep full precision).
# - float32 rounding is pack('e')/unpack('e') (explicit little-endian; see
#   uint_math.rb header and contract trap #4 -- Ruby has no native float32).
# - Screen-space derivatives use the FINE 2x2-quad record/replay model.
#
require_relative "uint_math"
require_relative "sampler"
require_relative "metal_division"

module NoisemakerCpu
  class Runtime
    # Blessed-arrayref-into-IVec equivalent: a plain Array subclass marking
    # an integer (ivec/uvec) vector so int-ness survives swizzles/copies.
    class IVec < Array
    end

    U32 = 0xFFFFFFFF
    INF = Float::INFINITY
    NAN = Float::NAN
    PI = 3.141592653589793

    # ---- private numeric helpers referenced by the COMPONENT dispatch
    # table (see far below). These are plain functions of their arguments
    # in Perl too (no $self) -- implemented here as Runtime class methods
    # (not instance methods) both for that structural parity and because a
    # frozen dispatch Hash of Method objects must be built once, at
    # class-load time, before any instance exists.

    def self._sign(x)
      return x if x.is_a?(Float) && x.nan?

      x > 0 ? 1.0 : (x < 0 ? -1.0 : 0.0)
    end

    # Ruby's native Math.sqrt/Math.log/Math.log2/Math.asin/Math.acos raise
    # Math::DomainError for out-of-domain input; Perl's POSIX:: equivalents
    # (like JS Math.*) silently return NaN. This is NOT one of the
    # contract's enumerated traps -- discovered and verified empirically
    # and is guarded at every domain-restricted
    # transcendental below, not just sqrt/log (whose guards Perl already
    # names `_safe_sqrt`/`_safe_log`).
    def self._safe_sqrt(x)
      return NAN if (x.is_a?(Float) && x.nan?) || x < 0

      Math.sqrt(x)
    end

    def self._safe_log(x)
      return NAN if (x.is_a?(Float) && x.nan?) || x < 0
      return -INF if x == 0

      Math.log(x)
    end

    # Not in Perl's Runtime.pm under this name (POSIX::log2 never raises,
    # so Perl's `log2` table entry has no guard) -- added because Ruby's
    # Math.log2 raises Math::DomainError on negative input.
    def self._safe_log2(x)
      return NAN if (x.is_a?(Float) && x.nan?) || x < 0
      return -INF if x == 0

      Math.log2(x)
    end

    # Added for the same reason as _safe_log2: Ruby's Math.asin/Math.acos
    # raise Math::DomainError outside [-1, 1]; Perl's POSIX::asin/acos (like
    # JS Math.asin/acos) return NaN.
    def self._safe_asin(x)
      return NAN if (x.is_a?(Float) && x.nan?) || x < -1 || x > 1

      Math.asin(x)
    end

    def self._safe_acos(x)
      return NAN if (x.is_a?(Float) && x.nan?) || x < -1 || x > 1

      Math.acos(x)
    end

    def self._nmin(a, b)
      return NAN if (a.is_a?(Float) && a.nan?) || (b.is_a?(Float) && b.nan?)

      a < b ? a : b
    end

    def self._nmax(a, b)
      return NAN if (a.is_a?(Float) && a.nan?) || (b.is_a?(Float) && b.nan?)

      a > b ? a : b
    end

    # Perl wraps `$x**$y` in `eval` and falls back to NaN if it dies. Ruby's
    # `**` has no Perl/JS/C analog for domain errors -- it instead returns a
    # Complex for a negative base with a non-integer exponent (e.g.
    # `(-1.0) ** 0.5 == (0.0+1.0i)`), which is NOT one of the contract's
    # traps and would silently poison every downstream float op with a
    # Complex value. Guarded by
    # replicating C pow()/JS Math.pow's domain rule directly: negative base
    # with a non-integer, finite exponent is NaN, matching perl/JS pow.
    def self._pow(x, y)
      return NAN if (x.is_a?(Float) && x.nan?) || (y.is_a?(Float) && y.nan?)

      xf = x.to_f
      yf = y.to_f
      return NAN if xf < 0 && yf.finite? && yf != yf.to_i

      r = xf**yf
      r.is_a?(Float) ? r : NAN
    rescue StandardError
      NAN
    end

    def self._clampf(x, lo, hi)
      _nmin(_nmax(x, lo), hi)
    end

    def self._mixf(a, b, t)
      a * (1.0 - t) + b * t
    end

    def self._smoothstepf(e0, e1, x)
      # IEEE zero-width band: e0==e1 yields nan/inf like JS, clamp resolves it.
      t = _clampf(NoisemakerCpu::UintMath.fdiv(x - e0, e1 - e0), 0.0, 1.0)
      t * t * (3.0 - 2.0 * t)
    end

    def self._glsl_modf(x, y)
      q = NoisemakerCpu::UintMath.fdiv(x, y)
      return NAN if q.is_a?(Float) && q.nan?

      x - y * _safe_floor(q)
    end

    # Perl POSIX::floor/ceil/trunc (like JS Math.floor/ceil/trunc) propagate
    # NaN/Infinity unchanged; Ruby's native Float#floor/#ceil/#truncate all
    # raise FloatDomainError on non-finite input (verified empirically; not
    # one of the contract's enumerated traps). Guarded here, once, and
    # reused by the COMPONENT table AND by _glsl_modf above.
    def self._safe_floor(x)
      return x if x.is_a?(Float) && !x.finite?
      return x if x == 0 # preserve -0.0 sign (Integer#floor.to_f loses it)

      x.floor.to_f
    end

    def self._safe_ceil(x)
      return x if x.is_a?(Float) && !x.finite?
      return x if x == 0

      x.ceil.to_f
    end

    def self._safe_trunc(x)
      return x if x.is_a?(Float) && !x.finite?
      return x if x == 0

      x.truncate.to_f
    end

    # ---- component-wise / relational dispatch tables (file-scope lexicals
    # in Perl; class constants here -- shared across all instances either
    # way). Must be defined after the helper class methods above (Ruby
    # evaluates class bodies top-to-bottom; `method(:_foo)` needs `_foo` to
    # already exist).

    COMPONENT = {
      "abs" => ->(x) { x.abs },
      "floor" => method(:_safe_floor),
      "ceil" => method(:_safe_ceil),
      "fract" => ->(x) { x - _safe_floor(x) },
      "sign" => method(:_sign),
      "sqrt" => method(:_safe_sqrt),
      "inversesqrt" => ->(x) { NoisemakerCpu::UintMath.fdiv(1.0, _safe_sqrt(x)) },
      "sin" => ->(x) { Math.sin(x) },
      "cos" => ->(x) { Math.cos(x) },
      "tan" => ->(x) { Math.tan(x) },
      "asin" => method(:_safe_asin),
      "acos" => method(:_safe_acos),
      "atan" => ->(x) { Math.atan(x) }, # native libm atan, matching Math.atan/np.arctan
      "sinh" => ->(x) { Math.sinh(x) },
      "cosh" => ->(x) { Math.cosh(x) },
      "tanh" => ->(x) { Math.tanh(x) },
      "isnan" => ->(x) { x.is_a?(Float) && x.nan? ? 1 : 0 },
      "exp" => ->(x) { Math.exp(x) },
      "log" => method(:_safe_log),
      "exp2" => ->(x) { 2**x }, # the JS oracle uses Math.pow(2, x) too; base is always positive so no Complex risk
      "log2" => method(:_safe_log2),
      "radians" => ->(x) { x * (PI / 180.0) },
      "degrees" => ->(x) { x * (180.0 / PI) },
      "min" => method(:_nmin),
      "max" => method(:_nmax),
      "pow" => method(:_pow),
      "clamp" => method(:_clampf),
      "mix" => method(:_mixf),
      "step" => ->(edge, x) { x < edge ? 0.0 : 1.0 },
      "smoothstep" => method(:_smoothstepf),
      "mod" => method(:_glsl_modf),
      "trunc" => method(:_safe_trunc),
      "round" => ->(x) { _safe_floor(x + 0.5) },
    }.freeze

    RELATIONAL = {
      "lessThan" => ->(a, b) { a < b ? 1 : 0 },
      "lessThanEqual" => ->(a, b) { a <= b ? 1 : 0 },
      "greaterThan" => ->(a, b) { a > b ? 1 : 0 },
      "greaterThanEqual" => ->(a, b) { a >= b ? 1 : 0 },
      "equal" => ->(a, b) { a == b ? 1 : 0 },
      "notEqual" => ->(a, b) { a != b ? 1 : 0 },
    }.freeze

    SWIZZLE = {
      "x" => 0, "y" => 1, "z" => 2, "w" => 3,
      "r" => 0, "g" => 1, "b" => 2, "a" => 3,
      "s" => 0, "t" => 1, "p" => 2, "q" => 3,
    }.freeze

    # Frozen swizzle names arrive from generated kernels as constant string
    # literals, so the per-call `sw.chars.map { SWIZZLE[c] }` work is pure
    # recomputation. Memoize the index arrays; keying by the string itself is
    # exact (frozen literals deduplicate, and dynamic strings hash by value).
    SWIZZLE_INDEX = Hash.new { |h, sw| h[sw] = sw.chars.map { |c| SWIZZLE.fetch(c) } }
    # NB: deliberately NOT frozen -- the default proc memoizes lazily. The
    # key space is bounded (all literals drawn from SWIZZLE above), so the
    # cache cannot grow unboundedly.

    # Frozen binary-op lambdas for the float path of #binary (pure functions
    # of their arguments, so sharing one frozen instance per op is exact and
    # avoids allocating a fresh lambda on every kernel call).
    BINARY_FLOAT_OPS = {
      "+" => ->(x, y) { x + y },
      "-" => ->(x, y) { x - y },
      "*" => ->(x, y) { x * y },
      "/" => ->(x, y) { NoisemakerCpu::UintMath.fdiv(x, y) },
      "%" => ->(x, y) { y == 0 ? NAN : x.remainder(y) },
    }.freeze

    LOGICAL_OPS = %w[== != < > <= >= && ||].freeze
    BITWISE_OPS = %w[& | ^ << >>].freeze

    # ---- construction ----

    def initialize
      @deriv_mode = nil # nil | 'record' | 'replay'
      @deriv_log = []
      @deriv_diffs = nil
      @deriv_i = 0
      # Per-render stdlib overrides (CPU adapters replace e.g. sin with a
      # range-reduced variant): name -> callable(*args) returning the value.
      @stdlib_override = {}
    end

    attr_reader :stdlib_override

    def begin_pixel(*); end

    # Every condition context the codegen emits (if/while/ternary/&&/||/!)
    # goes through this (contract trap #1): Integer 0 is truthy in Ruby,
    # unlike Perl, so a bare `if glsl_bool_value` would be wrong wherever
    # the value happens to be 0.
    def bool(x)
      # JS semantics: Boolean(NaN) is false (render3d's voxelTrace bounds
      # check runs on a NaN voxel[0] after the upstream generator's
      # `voxel[0] += step` string-concat quirk — `NaN >= 0` is false, and
      # the bare `NaN` must not be truthy either).
      x != 0 && x == x
    end

    # ---- screen-space derivatives (2x2-quad record/replay) ----

    def deriv_reset(mode, diffs = nil)
      @deriv_mode = mode
      @deriv_i = 0
      @deriv_log = []
      @deriv_diffs = diffs
    end

    def deriv_log
      @deriv_log
    end

    def dFdx(v)
      _deriv("dFdx", v)
    end

    def dFdy(v)
      _deriv("dFdy", v)
    end

    def fwidth(v)
      _deriv("fwidth", v)
    end

    # Per-pixel FINE screen-space derivatives, matching the reference
    # engine's wrapDerivatives: dFdx uses the pixel's own row (chosen by
    # y-parity), dFdy its own column (x-parity). `lanes` are the 4 recorded
    # quad-corner logs in [LL, LR, UL, UR] order (lower/upper x left/right,
    # bottom-left space).
    def deriv_fine(lanes, x_parity, y_parity)
      left = lanes[y_parity * 2]
      right = lanes[(y_parity * 2) + 1]
      bottom = lanes[x_parity]
      top = lanes[x_parity + 2]
      n = 0
      [left, right, bottom, top].each { |l| n = l.length if l.length > n }
      diffs = []
      (0...n).each do |i|
        lv = i < left.length ? left[i][1] : 0.0
        rv = i < right.length ? right[i][1] : lv
        bv = i < bottom.length ? bottom[i][1] : 0.0
        tv = i < top.length ? top[i][1] : bv
        xd = nil
        yd = nil
        wd = nil
        if !_is_vec(lv) && !_is_vec(rv) && !_is_vec(bv) && !_is_vec(tv)
          xd = f32(rv - lv)
          yd = f32(tv - bv)
          wd = f32(xd.abs + yd.abs)
        else
          w = 0
          [lv, rv, bv, tv].each { |v| w = v.length if _is_vec(v) && v.length > w }
          xdv = []
          ydv = []
          wdv = []
          (0...w).each do |k|
            l = _is_vec(lv) ? lv[k] : lv
            r = _is_vec(rv) ? rv[k] : rv
            b = _is_vec(bv) ? bv[k] : bv
            t = _is_vec(tv) ? tv[k] : tv
            x = f32(r - l)
            y = f32(t - b)
            xdv << x
            ydv << y
            wdv << f32(x.abs + y.abs)
          end
          xd = xdv
          yd = ydv
          wd = wdv
        end
        diffs << { "dFdx" => xd, "dFdy" => yd, "fwidth" => wd }
      end
      diffs
    end

    # ---- literals ----

    def f(x) # float literal
      # Literals repeat every agent/voxel iteration; memoize the f32 rounding.
      # Zero bypasses the cache: 0.0 and -0.0 collide in a Hash (eql?), so
      # caching them could lose the -0.0 sign.
      return f32(x) if x == 0
      (@f_memo ||= {})[x] ||= f32(x)
    end

    def i(x) # int literal
      x.to_i
    end

    # Callable both as the kernel-facing method rt.f32(x) and (bare, from
    # other instance methods below) as a plain scalar helper -- Perl needs
    # a `ref $_[0] ? ...` dual-mode trick for this; a single Ruby instance
    # method naturally serves both call shapes.
    def f32(x)
      [x].pack("e").unpack1("e")
    end

    # ---- construction of vectors ----

    # Build a vecN (width>1) or scalar (width==1) from scalars/vectors. One
    # scalar arg splats. Otherwise components are flattened in order and
    # truncated to exactly `width`. base int/uint builds an IVec (values
    # kept exact, not float32-rounded).
    def construct(width, *rest)
      # The codegen appends the base tag ('int'/'uint') as a literal
      # trailing string argument only for integer constructs; floats pass
      # no tag.
      base = "float"
      if !rest.empty? && !rest[-1].nil? && rest[-1].is_a?(String) && (rest[-1] == "int" || rest[-1] == "uint")
        base = rest.pop
      end
      supplied = rest.compact
      if base == "int" || base == "uint"
        # Truncate-and-wrap via u32 (Ruby Integers never overflow, unlike
        # Perl's IV_MAX-saturating int() -- see uint_math.rb); _s32 restores
        # the sign for int.
        wrap = if base == "uint"
                 # The oracle compiles uint() casts as ToInt32 (|0), NOT a
                 # u32 wrap: spookyTicker's `uint(rowSeed)` becomes
                 # (rowSeed|0), so a negative rowSeed stays SIGNED
                 # (-731041560), and (rowSeed|0) * 997 multiplies the signed
                 # value. Matching the oracle exactly.
                 ->(v) { _s32(NoisemakerCpu::UintMath.u32(v)) }
               else
                 ->(v) { _s32(NoisemakerCpu::UintMath.u32(v)) }
               end
        # GLSL array initializer mis-emitted by the transpiler as
        # construct(width, array(...)): a sole vector-of-vectors argument is
        # an array-typed initializer list, not a vector construct.
        if supplied.length == 1 && _is_vec(supplied[0]) && _is_vec(supplied[0][0])
          return supplied[0].dup
        end
        if supplied.length == 1 && !_is_vec(supplied[0]) && width > 1
          iv = wrap.call(supplied[0])
          return IVec.new(Array.new(width, iv))
        end
        ivals = []
        supplied.each do |c|
          if _is_vec(c)
            c.each { |e| ivals << wrap.call(e) }
          else
            ivals << wrap.call(c)
          end
        end
        # GLSL integer-vector constructors fill the remaining components
        # with 0 (the oracle's `?? 0` fill, pinned by noisemaker-for-cpu
        # bee1eb7): ivec3(ivec2(-4, 5)) is [-4, 5, 0] and a zero-argument
        # integer construct is all zeros.
        ivals.concat(Array.new(width - ivals.length, 0)) if ivals.length < width
        return ivals[0] if width == 1

        return IVec.new(ivals[0...width])
      end
      if width == 1
        c = supplied[0]
        raise "construct(1) requires a component" if c.nil?

        return f32(_is_vec(c) ? c[0] : c)
      end
      # Float twin of the int-path array-initializer guard above.
      if supplied.length == 1 && _is_vec(supplied[0]) && _is_vec(supplied[0][0])
        return supplied[0].dup
      end
      if supplied.length == 1 && !_is_vec(supplied[0])
        v = f32(supplied[0])
        return Array.new(width, v)
      end
      vals = []
      supplied.each do |c|
        if _is_vec(c)
          c.each { |e| vals << f32(e) }
        else
          vals << f32(c)
        end
      end
      raise "construct(#{width}) with no components" if vals.empty?
      if vals.length < width # pad by repeating last (defensive)
        vals += [vals[-1]] * (width - vals.length)
      end
      vals[0...width]
    end

    # A float-vector constructor that is an operand of fused arithmetic. The
    # oracle's JS substitutes each component expression into the arithmetic
    # (`vec3(a, b, c) / eps` is `[(a) / eps, ...]`), so the components stay
    # raw f64 until the fused result is stored -- NO f32 rounding here (that
    # single round belongs to the enclosing store; see
    # Codegen#_fused_operand).
    def construct_raw(width, *rest)
      rest.pop if !rest.empty? && rest[-1].is_a?(String) && (rest[-1] == "int" || rest[-1] == "uint")
      supplied = rest.compact
      if supplied.length == 1 && !_is_vec(supplied[0])
        return Array.new(width, supplied[0])
      end

      vals = []
      supplied.each do |c|
        if _is_vec(c)
          vals.concat(c.to_a)
        else
          vals << c
        end
      end
      raise "construct_raw(#{width}) with no components" if vals.empty?
      vals += [vals[-1]] * (width - vals.length) if vals.length < width

      vals[0...width]
    end

    # Pass-by-value copy of a function argument, coerced to the DECLARED
    # parameter's element type. Float params force float32 (GLSL implicit
    # conversion at the call boundary); int/uint params stay integer so a
    # uvecN hash seed keeps full precision.
    def copy(vec, base = nil)
      return f32(vec) unless _is_vec(vec)
      # GLSL array parameters can contain vectors; retain their shape and
      # value semantics (mirrors noisemaker-for-cpu 5de2bf8's copy guard:
      # Dither's palette arrays are vecN rows, not a flat scalar buffer).
      return vec.map { |row| copy(row) } if _is_vec(vec[0])

      return IVec.new(vec.map(&:to_i)) if base == "int" || base == "uint"

      vec.map { |c| f32(c) }
    end

    # ---- swizzles ----

    def swizzle(vec, sw)
      idx = SWIZZLE_INDEX[sw]
      if _is_ivec(vec)
        # JS arrays hold plain numbers: a NaN element (render3d's
        # `voxel[0] += step` string-concat quirk) reads back as NaN, not
        # FloatDomainError.
        return vec[idx[0]].is_a?(Float) && !vec[idx[0]].finite? ? vec[idx[0]] : vec[idx[0]].to_i if idx.length == 1

        return IVec.new(idx.map { |j| vec[j] })
      end
      # JS reads a stored f32 element (binary defers the round).
      return f32(vec[idx[0]]) if idx.length == 1

      idx.map { |j| f32(vec[j]) }
    end

    # Copy-on-write with GLSL value semantics; the emitted
    # `obj = rt.assign_swizzle(obj, ...)` rebinds obj to this fresh copy. A
    # stored vector is f32 in JS; snap the base and the assigned value.
    def assign_swizzle(vec, sw, value)
      idx = SWIZZLE_INDEX[sw]
      if _is_ivec(vec)
        v = IVec.new(vec)
        if _is_vec(value)
          val = value.to_a
          idx.each_index { |p| v[idx[p]] = val[p].to_i }
        else
          idx.each { |t| v[t] = value.to_i }
        end
        return v
      end
      v = vec.map { |c| f32(c) }
      if _is_vec(value)
        val = value.map { |c| f32(c) }
        idx.each_index { |p| v[idx[p]] = val[p] }
      else
        # Scalar writes snap too -- the store is into f32 storage.
        sv = f32(value)
        idx.each { |t| v[t] = sv }
      end
      v
    end

    # ---- operators ----

    def binary(op, a, b, width = nil, base = nil)
      base = "float" if base.nil?
      if LOGICAL_OPS.include?(op)
        return _logical(op, a, b)
      end
      if base == "int" || base == "uint" || BITWISE_OPS.include?(op)
        return _int_binary(op, a, b, base == "uint" ? "uint" : "int")
      end
      # Float path. JS semantics: SCALAR float arithmetic is raw f64 in the
      # compiled kernels (deferred rounding until a store), but VECTOR ops
      # go through the runtime's #binary, which F32-rounds each component
      # (out[index] = F32(operation(...))). Only round vector results.
      # Scalar-scalar fast path: skip closure construction and the
      # broadcast dispatch for the common hot-kernel case. Semantics are
      # identical to BINARY_FLOAT_OPS[op] applied to scalars (the lambdas
      # are pure arithmetic and fdiv), and _bc2 only routes non-Array
      # scalars straight to fn.call(a, b).
      if !a.is_a?(Array) && !b.is_a?(Array)
        case op
        when "+" then return a + b
        when "-" then return a - b
        when "*" then return a * b
        when "/" then return NoisemakerCpu::UintMath.fdiv(a, b)
        when "%" then return b == 0 ? NAN : a.remainder(b)
        end
      end
      fn = BINARY_FLOAT_OPS[op] or raise "unsupported binary op '#{op}'"
      r = _bc2(fn, a, b)
      return r if !_is_vec(a) && !_is_vec(b)

      r.pack("e*").unpack("e*")
    end

    # The oracle's compiled JS keeps a float-vector arithmetic chain RAW f64
    # when glsl-transpiler emits it as an inline pooled-array constructor or
    # a plain-Array `.map` (no Float32Array boundary): the components
    # accumulate f64 with a single f32 round at the next store. The codegen
    # routes exactly those forms here (see Codegen#_vec_binary_rounds);
    # everything that the oracle compiles to a vecN stdlib op or a
    # Float32Array#map keeps using #binary, which rounds each component.
    def binary_raw(op, a, b, width = nil, base = nil)
      base = "float" if base.nil?
      if LOGICAL_OPS.include?(op) || base == "int" || base == "uint" || BITWISE_OPS.include?(op)
        return binary(op, a, b, width, base)
      end

      fn = BINARY_FLOAT_OPS[op] or raise "unsupported binary op '#{op}'"
      _bc2(fn, a, b)
    end

    # Raw-JS scalar-OP-vector coercion inside whole-vector reassignment (the
    # codegen emits this only in that context -- see its _e_assign note).
    # The oracle's compiled comma-assign keeps such arithmetic as a raw JS
    # operator; JS coerces a Float32Array through toString, and
    # Number("a,b,c") is NaN for length>1 (observed live: the oracle's
    # noise3d type=50 cubes raymarch is all NaN and quantizes to black).
    def scalar_vec_coerce(op, a, b, width)
      vec_a = _is_vec(a) && a.length > 1
      vec_b = _is_vec(b) && b.length > 1
      if (vec_a || vec_b) && %w[* / + -].include?(op)
        nan = f32(Float::NAN)
        return nan if width.nil? || width == 1

        return Array.new(width, nan)
      end

      binary(op, a, b, width, "float")
    end

    def unary(op, a, width = nil)
      if op == "-"
        # Defer f32 rounding for vectors (negation is exact); scalars stay f64.
        return -a unless _is_vec(a)

        return a.map { |x| -x }
      end
      return _truthy(a) != 0 ? 0 : 1 if op == "!"
      return a if op == "+"

      raise "unsupported unary op '#{op}'"
    end

    # ---- component-wise builtins ----

    def component_wise(name, *args)
      ov = @stdlib_override[name]
      return ov.call(*args) if ov

      if name == "atan" && args.length == 2 # atan(y, x) -> atan2
        r = _bcn(->(y, x) { Math.atan2(y, x) }, *args)
        return _is_vec(r) ? r.pack("e*").unpack("e*") : f32(r)
      end
      if (rel = RELATIONAL[name]) # lessThan/equal/... -> bvec
        a, b = args.map { |x| _snap32(x) }
        r = _bcn(rel, a, b)
        return _is_vec(r) ? r : [r]
      end
      return _truthy(args[0]) != 0 ? 1 : 0 if name == "any"
      if name == "all"
        v = args[0]
        return _truthy(v) != 0 ? 1 : 0 unless _is_vec(v)

        v.each { |e| return 0 if e == 0 }
        return 1
      end
      if name == "not"
        v = args[0]
        return _truthy(v) != 0 ? 0 : 1 unless _is_vec(v)

        return v.map { |e| e == 0 ? 1 : 0 }
      end
      # Snap vector args to f32 first (JS applies these to stored
      # Float32Array values), then compute in float64 and round the result
      # to f32.
      fn = COMPONENT[name]
      raise "unsupported builtin '#{name}'" if fn.nil?

      if name == "fract"
        # JS fract(sin(dot)*const) sees the f64 product — the f32 truncation
        # happens only at storage. Snapping the scalar ARG to f32 here lost
        # ~2^-12 relative precision (hash3's fract(2203.1862...) → wrong
        # hash bit). fract the raw value, then round the RESULT.
        r = _bcn(fn, *args)
        return _is_vec(r) ? r.pack("e*").unpack("e*") : f32(r)
      end
      # Single-pass snap: avoid the any? + map double traversal; non-vector
      # args keep their original objects, vector args are snapped in place on
      # a shallow copy. Values are identical.
      snapped = nil
      i = 0
      n = args.length
      while i < n
        x = args[i]
        if x.is_a?(Array)
          (snapped ||= args.dup)[i] = _snap32(x)
        end
        i += 1
      end
      r = _bcn(fn, *(snapped || args))
      _is_vec(r) ? r.pack("e*").unpack("e*") : f32(r)
    end

    # ---- texture ----

    def texture(sampler, uv)
      # A sampler binding that the pass lists no input for reads transparent
      # black, as upstream's backends bind their default texture for a declared
      # sampler outside pass.inputs (upstream be8ed4cd). A non-Surface binding
      # that does exist stays an error.
      return [0.0, 0.0, 0.0, 0.0].map { |c| f32(c) } if sampler.nil?
      unless sampler.respond_to?(:data) && sampler.data
        raise TypeError, "GLSL texture sampler must be a Surface"
      end
      # Sample at f32 coords -- JS reads the uv from a stored Float32Array
      # (binary defers the round).
      u = f32(uv[0])
      v = f32(uv[1])
      filt = sampler.filter || "nearest"
      return NoisemakerCpu::Sampler.sample_bilinear(sampler, u, v) if filt == "linear"

      NoisemakerCpu::Sampler.sample_nearest_texel_bottom_left(sampler, u, v)
    end

    def fdiv(dividend, divisor)
      _bcn(NoisemakerCpu::MetalDivision.method(:divide), dividend, divisor)
    end

    def texture_size(sampler)
      [sampler.width.to_f, sampler.height.to_f]
    end

    def texel_fetch(sampler, coord, lod = nil)
      # Mirror texture(): an unbound sampler reads transparent black
      # (upstream be8ed4cd); a non-Surface binding that exists stays an error.
      return [0.0, 0.0, 0.0, 0.0].map { |c| f32(c) } if sampler.nil?
      unless sampler.respond_to?(:data) && sampler.data
        raise TypeError, "GLSL texelFetch sampler must be a Surface"
      end
      w = sampler.width
      h = sampler.height
      x = _safe_to_i(coord[0])
      x = 0 if x < 0
      x = w - 1 if x > w - 1
      # GL bottom-left origin -> top-down storage row flip (integer texel).
      ty = h - 1 - _safe_to_i(coord[1])
      ty = 0 if ty < 0
      ty = h - 1 if ty > h - 1
      i = ((ty * w) + x) * 4
      d = sampler.data
      d[i, 4]
    end

    # ---- uint32 / half-float primitives (delegate to bit-exact UintMath) ----

    def pcg3d(v)
      r = NoisemakerCpu::UintMath.pcg3d(v.map { |c| c.to_i & U32 })
      IVec.new(r)
    end

    def hash_uint(x)
      NoisemakerCpu::UintMath.hash_uint32(x.to_i & U32)
    end

    def hash_uint_lcg(x)
      NoisemakerCpu::UintMath.hash_uint_lcg(x.to_i & U32)
    end

    def float_bits_to_uint(x)
      NoisemakerCpu::UintMath.float_bits_to_uint(x.to_f)
    end

    def uint_bits_to_float(x)
      f32(NoisemakerCpu::UintMath.uint_bits_to_float(x.to_i & U32))
    end

    def pack_half_2x16(v)
      NoisemakerCpu::UintMath.pack_half_2x16([v[0].to_f, v[1].to_f])
    end

    def unpack_half_2x16(u)
      r = NoisemakerCpu::UintMath.unpack_half_2x16(NoisemakerCpu::UintMath.u32(u))
      r.pack("e*").unpack("e*")
    end

    def to_int(x)
      # GLSL int(float) truncates toward zero, then wraps. Route through u32
      # so huge floats WRAP mod 2**32 (Ruby Integers never saturate the way
      # Perl's IV does, so this wrap is still required for GLSL parity, just
      # not for the reason Perl needed it).
      return _s32(NoisemakerCpu::UintMath.u32(x)) unless _is_vec(x)

      IVec.new(x.map(&:to_i))
    end

    def to_uint(x)
      return NoisemakerCpu::UintMath.u32(x) unless _is_vec(x)

      IVec.new(x.map { |c| NoisemakerCpu::UintMath.u32(c) })
    end

    # The oracle's stdlib.umul (glsl-runtime.js: Math.imul(left, right) >>> 0)
    # -- exact mod-2^32 multiply for any ToInt32-pattern operands. compile-glsl
    # restoreUnsignedIntegerArithmetic (synced at noisemaker-for-cpu b68fdb8)
    # routes the restored scalar uint state chains' products through it instead
    # of the raw f64 multiply that loses the low bits past 2^53.
    def umul(a, b)
      NoisemakerCpu::UintMath.umul(a, b)
    end

    # JS `>>>` on scalar operands: ToUint32(a) shifted logically by
    # ToUint32(b) & 31, unsigned result. The restored scalar uint state
    # chains shift logically (`>>>`), while the raw lowered kernels the
    # general uint path mirrors keep the arithmetic `>>`.
    def ushr(a, b)
      NoisemakerCpu::UintMath.ushr(a, b)
    end

    # The canonical JS compiler lowers synth3d/noise3d's uvec4 hash into a
    # plain Array. Its compound assignments therefore use Number arithmetic
    # until each later bitwise operator applies ToInt32. Reproduce that one
    # generated-kernel behavior without weakening normal GLSL uint wrapping.
    def cpu_noise3d_hash4(p, seed)
      _exact_uint_lcg_hash(p, seed)
    end

    # synth/perlin's 3D `hash3` is the same LCG mix over a uvec3, and the
    # oracle's compile-glsl restoreUnsignedIntegerArithmetic rewrites it the
    # same way (cpu_umul and >>> 0 on every step), so it shares the exact
    # lowering.
    def cpu_perlin_hash3(p, seed)
      _exact_uint_lcg_hash(p, seed)
    end

    # Since noisemaker-for-cpu d13b0a2 the canonical uvec hash lowering
    # restores exact GLSL uint semantics (compile-glsl
    # restoreUnsignedIntegerArithmetic): every LCG mix runs through cpu_umul
    # (Math.imul >>> 0, i.e. exact mod-2^32) and every accumulate/shift/xor
    # wraps with >>> 0, instead of the old raw-f64 operators. Mirror that
    # exactly; the final >>> 0 makes the xor chain unsigned before the f32
    # snap. The seed offset rounds to f32 (cpu_float) before any sum
    # consumes it, and each lane sum rounds when stored into ps.
    # Component i mixes in q[i+1] * q[i+2] (indices mod n).
    def _exact_uint_lcg_hash(p, seed)
      # The oracle's cpuSeedOffset is cpu_float((seed) * 0.10000000149011612):
      # the f64 product rounds to f32 before any sum consumes it.
      seed_offset = f32(seed.to_f * f32(0.1))
      ps = p.map { |value| f32(value.to_f + seed_offset) }
      q = ps.map do |value|
        scaled = f32(value * 1000.0)
        # The oracle's `(x | 0)` maps NaN and +-Infinity to 0 (JS ToInt32);
        # Ruby's Float#to_i would raise on them.
        NoisemakerCpu::UintMath.u32(NoisemakerCpu::UintMath._int_operand(scaled) + 65_536)
      end
      n = q.length
      u32 = ->(value) { NoisemakerCpu::UintMath.u32(value) }
      umul = ->(left, right) { u32.call(_s32(left) * _s32(right)) }
      mix = lambda do
        (0...n).each { |i| q[i] = u32.call(q[i] + umul.call(q[(i + 1) % n], q[(i + 2) % n])) }
      end
      q.map! { |value| u32.call(umul.call(value, 1_664_525) + 1_013_904_223) }
      mix.call
      q.map! do |value|
        u32.call(_s32(value) ^ _s32(value >> 16))
      end
      mix.call
      xor = q.map { |value| u32.call(_s32(value)) }
             .reduce { |left, right| u32.call(_s32(left) ^ _s32(right)) }
      f32(xor).fdiv(4_294_967_296.0)
    end

    # canonicalFactory278 divides the uint components while they are still
    # JS Numbers, then stores the quotients in a Float32Array. A normal GLSL
    # vec3(uint) cast would round the integers first and changes the hash.
    def cpu_cell3d_hash_result(q)
      denominator = f32(4_294_967_295.0)
      # The oracle's cell3d hash feeds pcg results (hashUint32 ends with
      # >>>0 — UNSIGNED, glsl-runtime.js) into `cpu_float(_)/cpu_float(den)`.
      # The runtime's uint model stores ToInt32-signed values (the oracle's
      # |0 emission for uint arithmetic), so reinterpret the bits as
      # unsigned before the divide — the JS `_` was the unsigned number.
      q.map { |value| f32((value.to_i & 0xFFFFFFFF).to_f.fdiv(denominator)) }
    end

    # ---- vector geometry (snap args to f32; dot accumulates as an fma chain
    # with one f32 rounding per term, other helpers accumulate float64 and
    # round once) ----

    def dot(a, b)
      # JS stdlib dot (glsl-runtime.js) folds a dot product into a
      # fused-multiply-add chain with one f32 rounding per accumulated term
      # (GPU backends round per term): f64 products of f32 values are exact,
      # so rounding each a[i]*b[i] + sum to f32 keeps the single fma
      # rounding. crt/simplex feeds this dot into further RAW f64 slot
      # arithmetic (m0 = max(0.6 - dot(x0, x0), 0) → m0^4 * 42): the oracle's
      # dot result is the final f32, so f32(_dot_raw(snap32)) stays the exact
      # port (the extra round is an identity on an already-f32 value).
      f32(_dot_raw(_snap32(a), _snap32(b)))
    end

    def length(a)
      # JS length is F32(sqrt(dot)), and its dot is itself F32-rounded -- so
      # the squared magnitude is rounded to f32 before the sqrt.
      v = _snap32(a)
      f32(Math.sqrt(f32(_dot_raw(v, v))))
    end

    def distance(a, b)
      av = _snap32(a)
      bv = _snap32(b)
      # JS distance is length(subtract(a, b)): the vector subtract ROUNDS
      # each difference to f32 (a vecN stdlib op), and length rounds the dot
      # before the sqrt.
      d = (0...av.length).map { |idx| f32(av[idx] - bv[idx]) }
      f32(Math.sqrt(f32(_dot_raw(d, d))))
    end

    def normalize(a)
      v = _snap32(a)
      # JS normalize divides by length(), F32(sqrt(dot)), and that dot is
      # itself F32-rounded: the squared magnitude rounds to f32 before the
      # sqrt, exactly as in #length.
      mag = f32(Math.sqrt(f32(_dot_raw(v, v))))
      return Array.new(v.length, 0.0) if mag == 0.0

      v.map { |c| f32(c / mag) }
    end

    def cross(a, b)
      ax, ay, az = a
      bx, by, bz = b
      [
        f32((ay * bz) - (az * by)),
        f32((az * bx) - (ax * bz)),
        f32((ax * by) - (ay * bx)),
      ]
    end

    def reflect(i, n)
      d = _dot_raw(n, i)
      (0...i.length).map { |idx| f32(i[idx] - (2.0 * d * n[idx])) }
    end

    def refract(i, n, eta)
      e = eta.to_f
      d = _dot_raw(n, i)
      k = 1.0 - (e * e * (1.0 - (d * d)))
      return Array.new(i.length, 0.0) if k < 0.0

      c = (e * d) + Math.sqrt(k)
      (0...i.length).map { |idx| f32((e * i[idx]) - (c * n[idx])) }
    end

    # ---- matrices (flat, column-major: element [col*N + row]) ----

    def matrix_mult(a, b, dim)
      n = dim.to_i
      a_mat = a.length == n * n
      b_mat = b.length == n * n
      r = []
      if a_mat && b_mat # GLSL A*B, both column-major
        (0...n).each do |mi|
          (0...n).each do |mj|
            s = 0
            (0...n).each { |k| s += b[(mi * n) + k] * a[(k * n) + mj] }
            r[(mi * n) + mj] = f32(s)
          end
        end
      elsif a_mat # mat * vec
        (0...n).each do |mj|
          s = 0
          (0...n).each { |k| s += b[k] * a[(k * n) + mj] }
          r[mj] = f32(s)
        end
      else # vec * mat
        (0...n).each do |mi|
          s = 0
          (0...n).each { |k| s += b[(mi * n) + k] * a[k] }
          r[mi] = f32(s)
        end
      end
      r
    end

    def mat_col(mat, i, dim)
      n = dim.to_i
      c = i.to_i
      mat[(c * n)...((c + 1) * n)].map { |x| f32(x) }
    end

    # JS `dst = mat * src` where dst may ALIAS src: the compiled kernel
    # assigns components one at a time into the pooled Float32Array, and the
    # next component's dot product reads the already-overwritten element
    # (observed in gradient's `rotatedCentered = mat2(c,-s,s,c) * centered`
    # with rotatedCentered === centered). Compute sequentially with live
    # reads to reproduce that aliasing exactly.
    def matrix_mult_assign(dst, mat, src, dim)
      # `v = M * v` and `m = m * n` pass the destination as an operand; read
      # from a snapshot so no product reads a component it already overwrote.
      src = src.dup if src.equal?(dst)
      mat = mat.dup if mat.equal?(dst)
      n = dim.to_i
      vec = dst.length == n
      if vec
        (0...n).each do |mj|
          s = 0
          (0...n).each { |k| s += src[k] * mat[(k * n) + mj] }
          dst[mj] = f32(s)
        end
        return dst
      end
      (0...n).each do |mi|
        (0...n).each do |mj|
          s = 0
          (0...n).each { |k| s += src[(mi * n) + k] * mat[(k * n) + mj] }
          dst[(mi * n) + mj] = f32(s)
        end
      end
      dst
    end

    # Apple M4 Metal sin/cos lowering (glsl-runtime.js): exactly rounded
    # float32 fused multiply-add, then a multi-term float32 FMA quarter-turn
    # reduction followed by the hardware `sin_pt_2` product with UQ0.23 input
    # truncation and accumulator bias. filter/rotate's rotate2D routes its
    # cos/sin through these and applies its matrix with metal_rotate_mat2_vec2
    # (glsl-runtime.js metalRotateMat2Vec2's FMA schedule).
    M_F32 = ->(x) { [x].pack("e").unpack1("e") }
    M_TWO_OVER_PI = 2.0 / Math::PI
    M_HALF_PI = Math::PI / 2
    M_TWO_OVER_PI_HI = M_F32.call(M_TWO_OVER_PI)
    M_TWO_OVER_PI_LO = M_F32.call(M_TWO_OVER_PI - M_TWO_OVER_PI_HI)
    M_TWO_OVER_PI_LO2 = M_F32.call((M_TWO_OVER_PI - M_TWO_OVER_PI_HI) - M_TWO_OVER_PI_LO)
    M_UQ0_23_SCALE = 8388608
    M_SIN_PT2_BIAS = 2.0**-26

    def self._fma32(a, b, c)
      product = a * b
      sum = product + c
      back = sum - product
      error = (product - (sum - back)) + (c - back)
      rounded = M_F32.call(sum)
      return rounded if error == 0 || rounded == sum

      toward_sum = sum > rounded ? 1 : -1
      neighbor = if rounded == 0
        toward_sum * [1].pack("L<").unpack1("e")
      else
        bits = [rounded].pack("e").unpack1("L<")
        bits += (rounded > 0) == (toward_sum > 0) ? 1 : -1
        [bits].pack("L<").unpack1("e")
      end
      return rounded unless (rounded + neighbor).fdiv(2) == sum

      error > 0 ? _nmax(rounded, neighbor) : _nmin(rounded, neighbor)
    end

    # JS Math.round: floor(x + 0.5). Only used on quarter-turn quotients,
    # where the zero sign is numerically irrelevant.
    def self._js_round(x)
      return x if x.is_a?(Float) && !x.finite?

      (x + 0.5).floor.to_f
    end

    def self._metal_sin_pt2_product(y)
      return 0.0 if y == 0

      yq = _safe_floor(y * M_UQ0_23_SCALE).fdiv(M_UQ0_23_SCALE)
      quotient = yq == 0 ? M_HALF_PI : Math.sin(yq * M_HALF_PI).fdiv(yq)
      M_F32.call(y * M_F32.call(quotient - M_SIN_PT2_BIAS))
    end

    def self._metal_reduce_quarter_turn(value)
      x = M_F32.call(value)
      q = _js_round(x * M_TWO_OVER_PI)
      t = q.abs <= M_UQ0_23_SCALE ?
            _fma32(x, M_TWO_OVER_PI_LO2, _fma32(x, M_TWO_OVER_PI_LO, _fma32(x, M_TWO_OVER_PI_HI, -q))) :
            M_F32.call(x * M_TWO_OVER_PI - q)
      [q, t]
    end

    def self._metal_quarter_turn_sin(value)
      v = value.to_f
      return NAN if v.nan? || v.infinite?
      return v if v == 0

      q, t = _metal_reduce_quarter_turn(v)
      quad = ((q % 4) + 4) % 4
      ys = t.abs
      if (quad % 2) == 1
        mag = _metal_sin_pt2_product(M_F32.call(1 - ys))
        neg = quad == 3
      else
        mag = _metal_sin_pt2_product(ys)
        neg = (quad == 2) != t.negative?
      end
      neg ? -mag : mag
    end

    def self._metal_quarter_turn_cos(value)
      v = value.to_f
      return NAN if v.nan? || v.infinite?
      return 1.0 if v == 0

      q, t = _metal_reduce_quarter_turn(v)
      quad = ((q % 4) + 4) % 4
      ys = t.abs
      if (quad % 2) == 1
        mag = _metal_sin_pt2_product(ys)
        neg = (quad == 1) != t.negative?
      else
        mag = _metal_sin_pt2_product(M_F32.call(1 - ys))
        neg = quad == 2
      end
      neg ? -mag : mag
    end

    def metal_sin(x)
      self.class._metal_quarter_turn_sin(x)
    end

    def metal_cos(x)
      self.class._metal_quarter_turn_cos(x)
    end

    def metal_rotate_mat2_vec2(matrix, uv)
      vx = f32(uv[0])
      vy = f32(uv[1])
      uv[0] = self.class._fma32(f32(matrix[0]), vx, f32(f32(matrix[2]) * vy))
      uv[1] = self.class._fma32(f32(matrix[3]), vy, f32(f32(matrix[1]) * vx))
      uv
    end

    # ---- arrays (GLSL fixed-size arrays -> Ruby Arrays) ----

    def new_array(n, width = nil)
      n = n.to_i
      width = 1 if width.nil?
      return Array.new(n, 0.0) if width <= 1

      Array.new(n) { Array.new(width, 0.0) }
    end

    # JS `array[index]`: integer-valued indices within range select the
    # element; fractional, NaN or out-of-range indices read as undefined
    # (nil here, treated as 0 by the int/bitwise ops).
    def array_index(arr, idx)
      return nil unless arr.is_a?(Array)
      return nil if idx.nil? || (idx.is_a?(Float) && (idx.nan? || idx.infinite?))

      i = idx.is_a?(Integer) ? idx : (idx.to_i == idx ? idx.to_i : nil)
      return nil if i.nil? || i.negative? || i >= arr.length

      arr[i]
    end

    def array(elems)
      elems.dup
    end

    def bit_not(x)
      return _s32(-x.to_i - 1) unless _is_vec(x)

      IVec.new(x.map { |c| -c.to_i - 1 })
    end

    # JS Math.trunc of the raw f64 quotient. The oracle's compile-glsl
    # restoreIntegerDivision (synced at noisemaker-for-cpu d13b0a2100fb)
    # emits `Math.trunc(vec[i] / intName)` for statement-level int-typed
    # atlas divisions: GLSL int/int truncates toward zero, the old compiled
    # kernels kept the raw f64 quotient. Mirrors that lowering; NaN/Infinity
    # pass through like Math.trunc, and a negative zero quotient keeps its
    # sign (JS Math.trunc(-0.5) is -0).
    def trunc_div(a, b)
      q = a.to_f / b.to_f
      return q if q.nan? || q.infinite?

      t = q.truncate
      q.negative? && t.zero? ? -0.0 : t
    end

    private

    # NB: this class defines methods named `length`, `f`, and `i`
    # (kernel-facing methods, matching Perl's Runtime.pm which warns about
    # the same names colliding with builtins). Object/Kernel do not define
    # any of these by default, so no special handling is needed in Ruby.

    def _is_vec(v)
      v.is_a?(Array)
    end

    def _is_ivec(v)
      v.is_a?(IVec)
    end

    # Snap a float vector to f32 at a storage/consumption boundary. Int
    # vectors pass through unchanged.
    def _snap32(v)
      return v unless _is_vec(v)
      return v if _is_ivec(v)

      v.map { |c| f32(c) }
    end

    def _s32(x)
      ((x.to_i + 0x80000000) & U32) - 0x80000000
    end

    def _zero_like(v)
      return 0.0 unless _is_vec(v)

      Array.new(v.length, 0.0)
    end

    def _deriv(op, v)
      mode = @deriv_mode || ""
      if mode == "record"
        # Recorded values snap to f32 -- the reference records into a
        # Float32Array; recording raw deferred f64 would double-round
        # differently in deriv_fine.
        @deriv_log << [op, _is_vec(v) ? v.map { |c| f32(c) } : v]
        @deriv_i += 1
        return _zero_like(v)
      end
      if mode == "replay"
        d = if @deriv_i < @deriv_diffs.length
              @deriv_diffs[@deriv_i][op]
            else
              _zero_like(v)
            end
        @deriv_i += 1
        return d
      end
      _zero_like(v)
    end

    def _bc2(fn, a, b)
      if _is_vec(a)
        return (0...a.length).map { |idx| fn.call(a[idx], b[idx]) } if _is_vec(b)

        return a.map { |x| fn.call(x, b) }
      end
      return b.map { |x| fn.call(a, x) } if _is_vec(b)

      fn.call(a, b)
    end

    # N-ary broadcast: applies fn component-wise if any arg is a vector
    # (width taken from the first vector arg encountered), else calls fn
    # once on the plain scalars.
    def _bcn(fn, *args)
      w = nil
      vec_idx = nil
      i = 0
      n = args.length
      while i < n
        a = args[i]
        if a.is_a?(Array)
          w = a.length if w.nil?
          (vec_idx ||= []) << i
        end
        i += 1
      end
      return fn.call(*args) if w.nil?

      # Reuse one scratch row across component iterations instead of
      # allocating a fresh `args.map` array per component; fn.call consumes
      # the row before it is overwritten. Values are identical.
      # Vector positions are precomputed once, so each component iteration
      # only overwrites the row slots that actually vary.
      row = args.dup
      out = Array.new(w)
      idx = 0
      while idx < w
        j = 0
        n = vec_idx.length
        while j < n
          p = vec_idx[j]
          row[p] = args[p][idx]
          j += 1
        end
        out[idx] = fn.call(*row)
        idx += 1
      end
      out
    end

    def _int_binary(op, a, b, base)
      # The oracle's compiled kernels are JavaScript: `/` is float division
      # and `%` is the JS f64 remainder even where the GLSL declared int
      # (e.g. testPattern's `digits[i] = temp % 10; temp /= 10;` keeps
      # fractional digits, which then index arrays as NaN/undefined). Ruby
      # must reproduce that instead of GLSL's truncating int division.
      if base == "int" && %w[/ %].include?(op)
        # (f64 semantics; also applies to uint below)
      end
      if base == "uint" && %w[+ - * & | ^ << >>].include?(op)
        # The oracle's compiled kernels use RAW JavaScript operators on
        # uint-typed locals: + - * run in f64 with NO u32 wrap, and & | ^
        # << >> apply ToInt32 (signed). Uint wraps happen only at explicit
        # uint() casts / uint-typed stores (spookyTicker's hash_mix relies
        # on the unwrapped f64 product feeding ToInt32 shifts).
        # Scalar-scalar fast path: identical to the js lambda below, without
        # the per-call closure allocation and broadcast dispatch.
        if !a.is_a?(Array) && !b.is_a?(Array)
          x = a.nil? ? 0 : a
          y = b.nil? ? 0 : b
          case op
          when "+" then return x + y
          when "-" then return x - y
          when "*" then return x * y
          when "&" then return _s32(_s32(x) & _s32(y))
          when "|" then return _s32(_s32(x) | _s32(y))
          when "^" then return _s32(_s32(x) ^ _s32(y))
          when "<<" then return _s32(_s32(x) << (_s32(y) & 31))
          else return _s32(_s32(x) >> (_s32(y) & 31))
          end
        end
        js = lambda do |x, y|
          x = 0 if x.nil?
          y = 0 if y.nil?
          case op
          when "+" then x + y
          when "-" then x - y
          when "*" then x * y
          when "&" then _s32(_s32(x) & _s32(y))
          when "|" then _s32(_s32(x) | _s32(y))
          when "^" then _s32(_s32(x) ^ _s32(y))
          when "<<"
            # A uvecN << uvecN lowers to the oracle's integer-vector lshift
            # op (noisemaker-for-cpu 0670ceace1c0): a LOGICAL shift on the
            # full uint32 range (out = (left << right) >>> 0), matching GPU
            # semantics -- stipple's `f = ((n - i * d) << uvec2(12u)) / d`
            # needs the shifted fraction unsigned. Scalar uint << keeps
            # the signed JS-operator form below.
            if a.is_a?(Array) || b.is_a?(Array)
              NoisemakerCpu::UintMath.ushl(x, y)
            else
              _s32(_s32(x) << (_s32(y) & 31))
            end
          when ">>"
            # A uvecN >> uvecN lowers to the oracle's integer-vector rshift
            # op (noisemaker-for-cpu 61f1877): a LOGICAL shift on the full
            # uint32 range (out = (left >>> right) >>> 0), matching GPU
            # semantics -- scatterJitter's `h.xy >> uvec2(16u)` needs the
            # top hash bits unrounded and unsigned. Scalar uint >> keeps
            # the signed JS-operator form below.
            if a.is_a?(Array) || b.is_a?(Array)
              NoisemakerCpu::UintMath.ushr(x, y)
            else
              _s32(_s32(x) >> (_s32(y) & 31))
            end
          else _s32(_s32(x) >> (_s32(y) & 31))
          end
        end
        r = _bc2(js, a, b)
        return _is_vec(a) || _is_vec(b) ? IVec.new(r) : r
      end
      if (base == "int" || base == "uint") && (op == "/" || op == "%")
        # Scalar-scalar fast path: identical to the js lambdas below.
        if !a.is_a?(Array) && !b.is_a?(Array)
          x = a.nil? ? 0 : a
          y = b.nil? ? 0 : b
          if op == "/"
            return x.fdiv(y) unless y.zero?
            return Float::NAN if x.zero? || x.nan?
            return x.positive? ? Float::INFINITY : -Float::INFINITY
          else
            return Float::NAN if y.zero?
            return x - x.fdiv(y).truncate * y
          end
        end
        js = if op == "/"
               ->(x, y) do
                 x = 0 if x.nil?
                 y = 0 if y.nil?
                 return x.fdiv(y) unless y.zero?
                 return Float::NAN if x.zero? || x.nan?
                 x.positive? ? Float::INFINITY : -Float::INFINITY
               end
             else
               ->(x, y) do
                 x = 0 if x.nil?
                 y = 0 if y.nil?
                 return Float::NAN if y.zero?
                 x - x.fdiv(y).truncate * y
               end
             end
        r = _bc2(js, a, b)
        return _is_vec(a) || _is_vec(b) ? IVec.new(r) : r
      end
      # JS + - * on int-typed values also run in f64 (e.g. spookyTicker's
      # `localX = sx - cellX * CELL_W` keeps cellX fractional).
      if base == "int" && %w[+ - *].include?(op)
        # Scalar-scalar fast path: identical to the js lambda below.
        if !a.is_a?(Array) && !b.is_a?(Array)
          x = a.nil? ? 0 : a
          y = b.nil? ? 0 : b
          return op == "+" ? x + y : (op == "-" ? x - y : x * y)
        end
        js = ->(x, y) do
          x = 0 if x.nil?
          y = 0 if y.nil?
          op == "+" ? x + y : (op == "-" ? x - y : x * y)
        end
        r = _bc2(js, a, b)
        return _is_vec(a) || _is_vec(b) ? IVec.new(r) : r
      end
      a = 0 if a.nil?
      b = 0 if b.nil?
      return _int_scalar(op, a.to_i, b.to_i, base) unless _is_vec(a) || _is_vec(b)

      r = _bc2(->(x, y) { _int_scalar(op, x.to_i, y.to_i, base) }, a, b)
      IVec.new(r)
    end

    def _int_scalar(op, a, b, base)
      if base == "uint"
        a &= U32
        b &= U32
        case op
        when "+" then return NoisemakerCpu::UintMath.uadd(a, b)
        when "-" then return NoisemakerCpu::UintMath.usub(a, b)
        when "*" then return NoisemakerCpu::UintMath.umul(a, b)
        when "&" then return NoisemakerCpu::UintMath.uand(a, b)
        when "|" then return NoisemakerCpu::UintMath.uor(a, b)
        when "^" then return NoisemakerCpu::UintMath.uxor(a, b)
        when "<<" then return NoisemakerCpu::UintMath.ushl(a, b)
        when ">>" then return NoisemakerCpu::UintMath.ushr(a, b)
        when "/" then return b != 0 ? a / b : 0 # a,b non-negative (masked above): truncating == Ruby's Integer#/
        when "%" then return b != 0 ? a % b : 0 # ditto: no sign ambiguity when both operands are non-negative
        else raise "unsupported uint op '#{op}'"
        end
      end
      return _s32(a + b) if op == "+"
      return _s32(a - b) if op == "-"
      return _s32(a * b) if op == "*"
      return _s32(a & b) if op == "&"
      return _s32(a | b) if op == "|"
      return _s32(a ^ b) if op == "^"
      return _s32(a << (b & 31)) if op == "<<"
      if op == ">>"
        # Ruby's native `>>` on a negative Integer is already an ARITHMETIC
        # shift (arbitrary-precision two's complement sign-extends), unlike
        # Perl's raw `>>` on a negative IV (a 64-bit LOGICAL shift -- see
        # Perl Runtime.pm's own comment on this op, which then restores the
        # sign via _s32 as a fix-up). No logical-shift-then-resign
        # workaround is needed in Ruby; verified against both regression
        # goldens (-8 >> 2 == -2, -1 >> 31 == -1).
        return _s32(a >> (b & 31))
      end
      return b != 0 ? _s32(a.fdiv(b).truncate) : 0 if op == "/"
      return b != 0 ? _s32(a - (b * a.fdiv(b).truncate)) : 0 if op == "%"

      raise "unsupported int op '#{op}'"
    end

    def _truthy(v)
      return v.count { |x| x != 0 } if _is_vec(v)

      v != 0 ? 1 : 0
    end

    def _logical(op, a, b)
      if op == "==" || op == "!="
        if _is_vec(a) || _is_vec(b)
          all_eq = true
          n = _is_vec(a) ? a.length : b.length
          (0...n).each do |idx|
            x = _is_vec(a) ? a[idx] : a
            y = _is_vec(b) ? b[idx] : b
            if x != y
              all_eq = false
              break
            end
          end
          return op == "==" ? (all_eq ? 1 : 0) : (all_eq ? 0 : 1)
        end
        return op == "==" ? (a == b ? 1 : 0) : (a != b ? 1 : 0)
      end
      # Ordering comparisons are scalar-only (the codegen routes vector
      # comparisons to lessThan/greaterThan/...). Comparing Arrays here
      # would silently compare identity/contents oddly -- fail loudly
      # instead.
      raise "scalar relational '#{op}' applied to a vector" if _is_vec(a) || _is_vec(b)
      a = 0 if a.nil?
      b = 0 if b.nil?
      return a < b ? 1 : 0 if op == "<"
      return a > b ? 1 : 0 if op == ">"
      return a <= b ? 1 : 0 if op == "<="
      return a >= b ? 1 : 0 if op == ">="
      return (_truthy(a) != 0 && _truthy(b) != 0) ? 1 : 0 if op == "&&"
      return (_truthy(a) != 0 || _truthy(b) != 0) ? 1 : 0 if op == "||"

      raise "unsupported logical op '#{op}'"
    end

    def _dot_raw(a, b)
      # The oracle's dot folds into a fused-multiply-add chain: one f32
      # rounding per accumulated term (f64 products of f32 values are exact,
      # so the f64 add keeps the single final rounding of an fma). Every
      # caller routes through here — dot, length, distance, normalize,
      # reflect, refract — mirroring the JS stdlib, whose length/normalize/
      # reflect/refract all call the same dot helper.
      s = 0
      (0...a.length).each { |idx| s = f32((a[idx] * b[idx]) + s) }
      s
    end

    # Perl's bareword `int($coord->[N])` never raises; Ruby's Float#to_i
    # raises FloatDomainError on NaN/Infinity. u/v reaching texel_fetch are
    # expected finite (integer texel coordinates), but this guards the same
    # way sampler.rb does rather than crashing the render on a pathological
    # upstream divide-by-zero.
    def _safe_to_i(x)
      return 0 if x.is_a?(Float) && !x.finite?

      x.to_i
    end
  end
end
