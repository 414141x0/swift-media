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
    var border = 32
    var stride: Int { (width + 2 * border + 31) & ~31 }
    var colorStride: Int { stride / 2 }
    var start: Int { border * stride + border }
    var colorStart: Int { border / 2 * colorStride + border / 2 }
    var size: Int { stride * (height + 2 * border) }

    /// Repeats what is at the edges of a picture outside of them.
    func extend<T: FixedWidthInteger & BitwiseCopyable>(_ p: inout [T], isColor: Bool) {
        let w = isColor ? width / 2 : width, h = isColor ? height / 2 : height, s = isColor ? colorStride : stride, b = isColor ? border / 2 : border
        var m = p.mutableSpan
        for r in b..<b &+ h {
            let at = r &* s, first = m[at &+ b], last = m[at &+ b &+ w &- 1]
            for k in at..<at &+ b { m[k] = first }
            for k in at &+ b &+ w..<at &+ s { m[k] = last }
        }
        for r in 0..<b { for k in 0..<s { m[r &* s &+ k] = m[b &* s &+ k]; m[(b &+ h &+ r) &* s &+ k] = m[(b &+ h &- 1) &* s &+ k] } }
    }
}

/// The numbers of one picture.
struct Planes: Sendable {
    var y: [UInt8], u: [UInt8], v: [UInt8]
    init(_ l: PictureLayout) { y = [UInt8](repeating: 0, count: l.size); u = [UInt8](repeating: 128, count: l.size / 4); v = u }
}

/// A picture of a film. It keeps what the decoder made, and is only cut and converted when that is asked for.
public struct Picture: Sendable {
    /// What a decoder made, with eight bits for each number, or with more.
    enum Made: Sendable { case plain(Frame), wide(WideFrame, SIMD2<Int>) }
    /// How large it is to be seen.
    public let width: Int, height: Int
    /// When it is shown, in the units of its track.
    public internal(set) var time: Int
    public let colors: PictureColors
    /// How many bits each number of the film has.
    public let bits: Int
    let frame: Made, left: Int, top: Int

    /// The brightness of each pixel, row by row. What is finer than eight bits is rounded down.
    public var brightness: [UInt8] { numbers(0) }
    /// The two numbers for the colour, each for two rows and columns of pixels.
    public var blueness: [UInt8] { numbers(1) }
    public var redness: [UInt8] { numbers(2) }
    /// The numbers with all their bits: 0 for brightness, 1 and 2 for the colour.
    public func fullNumbers(_ plane: Int) -> [UInt16] {
        switch frame {
        case .plain(let f): cut(plane == 0 ? f.planes.y : plane == 1 ? f.planes.u : f.planes.v, f.layout, isColor: plane > 0) { UInt16($0) }
        case .wide(let f, _): cut(f.planes[plane], f.layout, isColor: plane > 0) { $0 }
        }
    }
    private func numbers(_ plane: Int) -> [UInt8] {
        switch frame {
        case .plain(let f): return cut(plane == 0 ? f.planes.y : plane == 1 ? f.planes.u : f.planes.v, f.layout, isColor: plane > 0) { $0 }
        case .wide(let f, let bits): let down = UInt16(bits[plane > 0 ? 1 : 0] - 8); return cut(f.planes[plane], f.layout, isColor: plane > 0) { UInt8(truncatingIfNeeded: $0 &>> down) }
        }
    }
    @inline(__always) private func cut<A: BitwiseCopyable, B>(_ p: [A], _ l: PictureLayout, isColor: Bool, _ change: (A) -> B) -> [B] {
        let half = isColor ? 1 : 0, stride = isColor ? l.colorStride : l.stride, w = (width + half) >> half, h = (height + half) >> half
        let start = (isColor ? l.colorStart : l.start) + top >> half * stride + left >> half
        return [B](capacity: w * h) { out in for r in 0..<h { let s = p.span.extracting(start + r * stride..<start + r * stride + w); for i in 0..<w { out.append(change(s[i])) } } }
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
