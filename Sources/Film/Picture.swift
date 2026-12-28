// Film/Picture.swift
// Pictures as films have them: brightness for each pixel, and colour for four at a time, or for two, or for each.

/// How the numbers of a picture become red, green and blue.
public struct PictureColors: Sendable, Equatable {
    /// The numbers that the standards have for this. 1 is what high definition has, 5 and 6 older films, 9 new ones with more colours. 2 is not known.
    public var primaries = 2, transfer = 2, matrix = 2
    /// Whether 0 is black and the largest number white, instead of a bit more and less.
    public var isFull = false
    public init() {}
}

/// Where the numbers of a picture are while it is made, and once it is done.
///
/// A finished picture is kept in bands of 64 rows. Each also has some of the rows before them, so that everything a block is made from is in a
/// single one, and what is around the picture: the colour of the nearest edge.
struct PictureLayout: Sendable, Equatable {
    /// Without what is around it.
    let width: Int, height: Int
    /// How many numbers there are at its sides, and how many rows above and below. Of colours there are as many as `fewer` says.
    let border: Int, room: Int
    /// How many rows a band has.
    let high: Int
    let stride: Int, colorStride: Int, start: Int, colorStart: Int, size: Int
    /// How many bands there are.
    let count: Int
    /// Whether there are half as many colours, across and down: 1 if so, and 0 if there is one for each pixel.
    let fewer: SIMD2<Int>

    /// - Parameter isWhole: Whether all of it is one band.
    init(width: Int, height: Int, border: Int = 32, room: Int = 24, isWhole: Bool = false, fewer: SIMD2<Int> = SIMD2(1, 1)) {
        self.width = width; self.height = height; self.border = border; self.room = room; self.fewer = fewer
        high = isWhole ? max((height + 1) & ~1, 2) : 64
        stride = (width + 2 * border + 31) & ~31; colorStride = stride >> fewer.x
        start = room * stride + border; colorStart = room >> fewer.y * colorStride + border >> fewer.x; size = stride * (height + 2 * room)
        count = max((height + high - 1) / high, 1)
    }
    /// The band that has a row, and what a block needs of the rows before it. Rows outside of the picture are in the nearest one.
    @inline(__always) func band(_ row: Int) -> Int { min(max(row, 0) / high, count &- 1) }
    /// Where in a band the first number of row 0 would be: 0 for brightness, 1 and 2 for the colours, which come after it.
    @inline(__always) func start(_ plane: Int, _ band: Int) -> Int {
        if plane == 0 { return start &- band &* high &* stride }
        return rows(band) &* stride &+ (plane &- 1) &* colorRows(rows(band)) &* colorStride &+ colorStart &- (band &* high) &>> fewer.y &* colorStride
    }
    /// Where the first number of a row is, if all of the picture is in one piece.
    @inline(__always) func start(_ plane: Int, y: Int) -> Int { plane == 0 ? start &+ y &* stride : colorStart &+ y &* colorStride }
    @inline(__always) private func rows(_ band: Int) -> Int { band == count &- 1 ? height &- band &* high &+ 2 &* room : high &+ room }
    /// How many rows of colours there are for as many of brightness.
    @inline(__always) func colorRows(_ n: Int) -> Int { (n &+ fewer.y) &>> fewer.y }
    /// Whether a plane has half as many numbers, across and down.
    @inline(__always) func fewer(_ plane: Int) -> SIMD2<Int> { plane == 0 ? .zero : fewer }
    /// How many numbers all of a plane has, with what is around it.
    func size(plane: Int) -> Int { plane == 0 ? size : colorStride * colorRows(height + 2 * room) }

    /// Puts what belongs to a band behind `out`, and first what is around the picture there.
    /// - Parameter from: Where the plane begins, if there is more than one.
    func add<T: FixedWidthInteger & BitwiseCopyable>(_ k: Int, _ p: inout [T], from: Int = 0, isColor: Bool, to out: inout [T]) {
        let half = fewer(isColor ? 1 : 0), w = (width + half.x) >> half.x, s = stride >> half.x, b = border >> half.x, r = room >> half.y, first = (k * high) >> half.y, end = (min((k + 1) * high, height) + half.y) >> half.y
        do {
            var m = p.mutableSpan
            for y in first..<end {
                let at = from &+ (r &+ y) &* s, left = m[at &+ b], right = m[at &+ b &+ w &- 1]
                for i in at..<at &+ b { m[i] = left }
                for i in at &+ b &+ w..<at &+ s { m[i] = right }
            }
            if k == 0 { for y in 0..<r { for i in 0..<s { m[from &+ y &* s &+ i] = m[from &+ r &* s &+ i] } } }
            if k == count - 1 { for y in r + end..<r + end + r { for i in 0..<s { m[from &+ y &* s &+ i] = m[from &+ (r &+ end &- 1) &* s &+ i] } } }
        }
        out += p[from + first * s..<from + ((k == count - 1 ? end + r : end) + r) * s]
    }
    /// How many numbers a band has.
    func size(_ band: Int) -> Int { rows(band) * stride + 2 * colorRows(rows(band)) * colorStride }
}

/// Where a block of 8 by 8 pixels came from.
struct Travel: Sendable {
    /// How far it was away there, across and down, for the first picture and then the second.
    var motion = SIMD4<Int16>.zero
    /// Which pictures those were. 0 is none.
    var from = SIMD2<UInt8>.zero
    /// How often blocks near it say that this happened, and where the motion of its parts is, if it is cut.
    var kind: UInt8 = 0, parts: Int32 = -1
}

/// The numbers of one picture.
struct Planes: Sendable {
    var y: [UInt8], u: [UInt8], v: [UInt8]
    init(_ l: PictureLayout) { y = [UInt8](repeating: 0, count: l.size); u = [UInt8](repeating: 128, count: l.size(plane: 1)); v = u }
}

/// A picture of a film. It keeps what the decoder made, and is only cut and converted when that is asked for.
public struct Picture: Sendable {
    /// How large it is to be seen.
    public let width: Int, height: Int
    /// When it is shown, in the units of its track.
    public internal(set) var time: Int
    public let colors: PictureColors
    /// How many bits each number of the film has.
    public let bits: Int
    /// How many numbers there are for each of both colours, across and down: one for every two pixels, or for every pixel.
    public var colorWidth: Int { (width + frame.layout.fewer.x) >> frame.layout.fewer.x }
    public var colorHeight: Int { (height + frame.layout.fewer.y) >> frame.layout.fewer.y }
    /// The same for its colours.
    var colorBits: Int
    let frame: Frame, left: Int, top: Int

    init(width: Int, height: Int, time: Int, colors: PictureColors, bits: Int, colorBits: Int, frame: Frame, left: Int, top: Int) {
        self.width = width; self.height = height; self.time = time; self.colors = colors; self.bits = bits; self.colorBits = colorBits; self.frame = frame; self.left = left; self.top = top
    }

    /// How many bytes a number takes where it is kept.
    public var bytesPerNumber: Int { frame.band(0).wide.isEmpty ? 1 : 2 }
    /// Gives away all numbers where they are, without a copy, some rows at a time. It is how a GPU gets them.
    /// - Parameter body: Is given the plane, which is 0 for brightness and 1 and 2 for the colours, rows of it, what is there from the first
    ///   number of the first row to the last one of the last row, and how many bytes there are from row to row.
    public func forEachPart<E: Error>(_ body: (_ plane: Int, _ rows: Range<Int>, _ numbers: RawSpan, _ bytesPerRow: Int) throws(E) -> Void) throws(E) {
        for plane in 0..<3 {
            let half = frame.layout.fewer(plane), w = (width + half.x) >> half.x, h = (height + half.y) >> half.y, high = frame.layout.high >> half.y, stride = frame.layout.stride >> half.x
            var r = 0
            while r < h {
                let y = top >> half.y + r, n = min(high - y % high, h - r), (band, at) = frame.row(plane, y), i = at + left >> half.x, end = i + (n - 1) * stride + w
                let bytes = band.bytes, wide = band.wide
                if wide.isEmpty { try body(plane, r..<r + n, bytes.span.extracting(i..<end).bytes, stride) } else { try body(plane, r..<r + n, wide.span.extracting(i..<end).bytes, stride * 2) }
                r += n
            }
        }
    }

    /// The brightness of each pixel, row by row. What is finer than eight bits is rounded down.
    public var brightness: [UInt8] { numbers(0) }
    /// The two numbers for the colour, of which there are `colorHeight` rows with `colorWidth` each.
    public var blueness: [UInt8] { numbers(1) }
    public var redness: [UInt8] { numbers(2) }
    /// The numbers with all their bits: 0 for brightness, 1 and 2 for the colour.
    public func fullNumbers(_ plane: Int) -> [UInt16] { cut(plane, { UInt16($0) }, { $0 }) }
    private func numbers(_ plane: Int) -> [UInt8] { let down = UInt16((plane > 0 ? colorBits : bits) - 8); return cut(plane, { $0 }, { UInt8(truncatingIfNeeded: $0 &>> down) }) }
    @inline(__always) private func cut<T>(_ plane: Int, _ plain: (UInt8) -> T, _ wide: (UInt16) -> T) -> [T] {
        let half = frame.layout.fewer(plane), w = (width + half.x) >> half.x, h = (height + half.y) >> half.y
        return [T](capacity: w * h) { out in
            for r in 0..<h {
                let (b, at) = frame.row(plane, top >> half.y + r), i = at + left >> half.x
                let bytes = b.bytes, all = b.wide
                if all.isEmpty { let s = bytes.span.extracting(i..<i + w); for k in 0..<w { out.append(plain(s[k])) } }
                else { let s = all.span.extracting(i..<i + w); for k in 0..<w { out.append(wide(s[k])) } }
            }
        }
    }
}

/// What one part of a picture was made from: where it was in one or two others.
struct Motion: Sendable {
    /// For each four by four pixels, in quarters of a pixel, and for each eight by eight which one of a list it was, or -1 for none, and the
    /// number of that picture. Those of the second list come after all of the first.
    var vectors: [SIMD2<Int16>] = [], places: [Int8] = [], pictures: [Int32] = []
    /// Which blocks have every other line, if there are such.
    var cuts: [UInt8] = []
    init() {}
    init(blocks n: Int) { vectors = [SIMD2<Int16>](repeating: .zero, count: 2 * n); places = [Int8](repeating: -1, count: n / 2); pictures = [Int32](repeating: -1, count: n / 2) }
    /// What some rows of blocks had.
    func rows(_ r: Range<Int>, wide: Int, high: Int) -> Motion {
        var m = Motion()
        m.vectors.reserveCapacity(r.count * wide * 32); m.places.reserveCapacity(r.count * wide * 8); m.pictures.reserveCapacity(r.count * wide * 8)
        for l in 0..<2 {
            let v = (l * high + r.lowerBound) * wide * 16, p = (l * high + r.lowerBound) * wide * 4
            m.vectors += vectors[v..<v + r.count * wide * 16]; m.places += places[p..<p + r.count * wide * 4]; m.pictures += pictures[p..<p + r.count * wide * 4]
        }
        return m
    }
}
