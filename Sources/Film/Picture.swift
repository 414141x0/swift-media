// Film/Picture.swift
// Pictures as films have them: brightness for each pixel, and colour for four at a time.

/// How the numbers of a picture become red, green and blue.
public struct PictureColors: Sendable, Equatable {
    /// The numbers that the standards have for this. 1 is what high definition has, 5 and 6 older films, 9 new ones with more colours. 2 is not known.
    public var primaries = 2, transfer = 2, matrix = 2
    /// Whether 0 is black and the largest number white, instead of a bit more and less.
    public var isFull = false
    public init() {}
}

/// Where the numbers of pictures are, all of the same film.
struct PictureLayout: Sendable, Equatable {
    /// Without what is around it.
    var width = 0, height = 0
    /// How many numbers there are around it, so that things that move in from outside are there: the colour of the nearest edge.
    static let border = 32
    var stride: Int { (width + 2 * Self.border + 31) & ~31 }
    var colorStride: Int { stride / 2 }
    var start: Int { Self.border * stride + Self.border }
    var colorStart: Int { Self.border / 2 * colorStride + Self.border / 2 }
    var size: Int { stride * (height + 2 * Self.border) }
}

/// The numbers of one picture.
struct Planes: Sendable {
    var y: [UInt8], u: [UInt8], v: [UInt8]
    init(_ l: PictureLayout) { y = [UInt8](repeating: 0, count: l.size); u = [UInt8](repeating: 128, count: l.size / 4); v = u }

    /// Repeats what is at the edges outside of them.
    mutating func extend(_ l: PictureLayout) {
        Self.extend(&y, l.width, l.height, l.stride, PictureLayout.border)
        Self.extend(&u, l.width / 2, l.height / 2, l.colorStride, PictureLayout.border / 2)
        Self.extend(&v, l.width / 2, l.height / 2, l.colorStride, PictureLayout.border / 2)
    }
    private static func extend(_ p: inout [UInt8], _ w: Int, _ h: Int, _ stride: Int, _ border: Int) {
        var m = p.mutableSpan
        var d = m.mutableBytes
        for r in 0..<h {
            let at = (r &+ border) &* stride, a = SIMD16<UInt8>(repeating: d.bytes.load(fromByteOffset: at &+ border, as: UInt8.self)), b = SIMD16<UInt8>(repeating: d.bytes.load(fromByteOffset: at &+ border &+ w &- 1, as: UInt8.self))
            for k in Swift.stride(from: 0, to: border, by: 16) { d.storeBytes(of: a, toByteOffset: at &+ k, as: SIMD16<UInt8>.self); d.storeBytes(of: b, toByteOffset: at &+ border &+ w &+ k, as: SIMD16<UInt8>.self) }
        }
        for r in 0..<border {
            for (from, to) in [(border, r), (border + h - 1, border + h + r)] {
                for k in Swift.stride(from: 0, to: stride, by: 16) { d.storeBytes(of: d.bytes.load(fromByteOffset: from * stride + k, as: SIMD16<UInt8>.self), toByteOffset: to * stride + k, as: SIMD16<UInt8>.self) }
            }
        }
    }
}

/// A picture of a film. It keeps what the decoder made, and is only cut and converted when that is asked for.
public struct Picture: Sendable {
    /// How large it is to be seen.
    public let width: Int, height: Int
    /// When it is shown, in the units of its track.
    public internal(set) var time: Int
    public let colors: PictureColors
    let frame: Frame, left: Int, top: Int

    /// The brightness of each pixel, row by row.
    public var brightness: [UInt8] { Self.cut(frame.planes.y, frame.layout.start + top * frame.layout.stride + left, frame.layout.stride, width, height) }
    /// The two numbers for the colour, each for two rows and columns of pixels.
    public var blueness: [UInt8] { cut(frame.planes.u) }
    public var redness: [UInt8] { cut(frame.planes.v) }
    private func cut(_ p: [UInt8]) -> [UInt8] {
        Self.cut(p, frame.layout.colorStart + top / 2 * frame.layout.colorStride + left / 2, frame.layout.colorStride, (width + 1) / 2, (height + 1) / 2)
    }
    private static func cut(_ p: [UInt8], _ start: Int, _ stride: Int, _ w: Int, _ h: Int) -> [UInt8] {
        [UInt8](capacity: w * h) { out in for r in 0..<h { let s = p.span.extracting(start + r * stride..<start + r * stride + w); for i in 0..<w { out.append(s[i]) } } }
    }
}

/// What one part of a picture was made from: where it was in one or two others.
struct Motion: Sendable {
    /// For each four by four pixels, in quarters of a pixel, and for each eight by eight which one of a list it was, or -1 for none, and the
    /// number of that picture. Those of the second list come after all of the first.
    var vectors: [SIMD2<Int16>] = [], places: [Int8] = [], pictures: [Int32] = []
    init() {}
    init(blocks n: Int) { vectors = [SIMD2<Int16>](repeating: .zero, count: 2 * n); places = [Int8](repeating: -1, count: n / 2); pictures = [Int32](repeating: -1, count: n / 2) }
}

/// A picture that is finished, and that others can be made from.
final class Frame: Sendable {
    let layout: PictureLayout, planes: Planes, motion: Motion
    /// Different for each picture of a film.
    let number: Int32
    /// Where it is in the order in which pictures are shown.
    let order: Int
    init(_ layout: PictureLayout, _ planes: Planes, _ motion: Motion, number: Int32, order: Int) { self.layout = layout; self.planes = planes; self.motion = motion; self.number = number; self.order = order }
}
