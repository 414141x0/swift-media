// MediaBits/Numbers.swift
// The few functions of real numbers that decoders need for their tables, so that they need no library for them.

/// Sine and cosine of an angle.
public func sineAndCosine(_ x: Double) -> (sine: Double, cosine: Double) {
    let turns = (x / (.pi / 2)).rounded(.toNearestOrEven), r = x - turns * (.pi / 2), rr = r * r
    var s = 0.0, c = 0.0, i = 20.0
    while i > 0 { c = (1 + c) * -rr / (i * (i - 1)); s = (1 + s) * -rr / (i * (i + 1)); i -= 2 }
    let sine = r * (1 + s), cosine = 1 + c
    return switch Int(turns) & 3 { case 0: (sine, cosine); case 1: (cosine, -sine); case 2: (-sine, -cosine); default: (-cosine, sine) }
}
/// `x` to the power of 4/3, for numbers that aren't negative.
public func powerOf43(_ x: Double) -> Double {
    if x <= 0 { return 0 }
    var r = Double(sign: .plus, exponent: Int((Double(x.exponent) / 3).rounded(.down)), significand: 1.3)
    for _ in 0..<8 { r -= (r * r * r - x) / (3 * r * r) }
    return x * r
}
/// 2 to the power of a number of quarters.
@inlinable public func twoToThe(quarters n: Int) -> Double {
    let part = switch n & 3 { case 0: 1.0; case 1: 1.189207115002721; case 2: 1.4142135623730951; default: 1.681792830507429 }
    return Double(sign: .plus, exponent: n >> 2, significand: part)
}

extension SIMD8<Float> {
    /// The last first.
    @inlinable @inline(__always) public var reversed: Self { Self(self[7], self[6], self[5], self[4], self[3], self[2], self[1], self[0]) }
}
extension SIMD4<Float> {
    @inlinable @inline(__always) public var reversed: Self { Self(self[3], self[2], self[1], self[0]) }
    /// With another sign where the highest bit of `signs` is set, which has no others.
    @inlinable @inline(__always) public func negated(where signs: SIMD4<UInt32>) -> Self {
        let b = SIMD4<UInt32>(self[0].bitPattern, self[1].bitPattern, self[2].bitPattern, self[3].bitPattern) ^ signs
        return Self(Float(bitPattern: b[0]), Float(bitPattern: b[1]), Float(bitPattern: b[2]), Float(bitPattern: b[3]))
    }
}
/// e to the power of `x`.
public func exponential(_ x: Double) -> Double {
    let n = (x / 0.6931471805599453).rounded(), r = x - n * 0.6931471805599453
    if n < -1000 { return 0 }
    var s = 1.0, i = 14.0
    while i > 0 { s = 1 + s * r / i; i -= 1 }
    return Double(sign: .plus, exponent: Int(min(n, 1000)), significand: s)
}
/// The angle that has a tangent, which isn't negative.
public func arcTangent(_ x: Double) -> Double {
    if x > 1 { return .pi / 2 - arcTangent(1 / x) }
    // Half of the angle, twice, so that the series is short.
    let a = x / (1 + (1 + x * x).squareRoot()), b = a / (1 + (1 + a * a).squareRoot()), bb = b * b
    var s = 0.0, i = 25.0
    while i > 0 { s = 1 / i - bb * s; i -= 2 }
    return 4 * b * s
}
