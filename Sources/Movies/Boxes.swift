// Movies/Boxes.swift
// What films, music and pictures of many kinds are packed in: boxes with a name, which hold numbers or other boxes.

internal import MediaBits

/// Four letters, as formats have them for names.
public struct FourLetters: Sendable, Hashable, ExpressibleByStringLiteral, CustomStringConvertible {
    public var value: UInt32
    @inlinable public init(_ value: UInt32) { self.value = value }
    public init(stringLiteral s: StaticString) { var v: UInt32 = 0; for c in s.description.utf8 { v = v << 8 | UInt32(c) }; value = v }
    public var description: String { String(decoding: (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) }, as: UTF8.self) }
}

/// Reads whole numbers of a box, the highest byte first. Behind its end there are only zeros, and `isShort` tells.
struct Fields: ~Escapable {
    let bytes: RawSpan
    var position: Int

    @_lifetime(copy bytes) init(_ bytes: RawSpan, at position: Int = 0) { self.bytes = bytes; self.position = position }
    var left: Int { bytes.byteCount - position }
    var isShort: Bool { position > bytes.byteCount }
    @_lifetime(self: copy self) mutating func take(_ n: Int) -> Int {
        var v = 0
        for i in position..<position + n { v = v << 8 | (i >= 0 && i < bytes.byteCount ? Int(bytes.load(fromByteOffset: i, as: UInt8.self)) : 0) }
        position += n
        return v
    }
    @_lifetime(self: copy self) mutating func signed(_ n: Int) -> Int { let v = take(n), s = 64 - n * 8; return (v << s) >> s }
    @_lifetime(self: copy self) mutating func name() -> FourLetters { FourLetters(UInt32(take(4))) }
    @_lifetime(self: copy self) mutating func skip(_ n: Int) { position += n }
}

/// A part of the data with a name.
struct Box {
    var name: FourLetters, start: Int, end: Int

    /// The boxes in a range, one after the other. What isn't whole is left out, but for the last one of a file.
    static func all(_ d: RawSpan, _ range: Range<Int>) -> [Box] {
        var boxes: [Box] = [], i = range.lowerBound
        let end = min(range.upperBound, d.byteCount)
        while i + 8 <= end {
            var f = Fields(d, at: i), n = f.take(4)
            let name = f.name()
            if n == 1 { n = f.take(8) } else if n == 0 { n = end - i }
            guard n >= f.position - i, n <= end - i || name == "mdat" else { break }
            boxes.append(Box(name: name, start: f.position, end: min(i + n, end)))
            if n > end - i { break }
            i += n
        }
        return boxes
    }
    /// The boxes of a whole file, of which only the heads are read.
    static func all(_ w: inout MediaWindow) -> [Box] {
        var boxes: [Box] = [], i = 0
        while i + 8 <= w.source.count {
            let (bytes, r) = w.take(i..<i + 16)
            var f = Fields(bytes.span.bytes, at: r.lowerBound), n = f.take(4)
            let name = f.name()
            if n == 1 { n = f.take(8) } else if n == 0 { n = w.source.count - i }
            let head = f.position - r.lowerBound
            // What is cut off at the end can still have samples.
            guard n >= head, n <= w.source.count - i || name == "mdat", !f.isShort else { break }
            boxes.append(Box(name: name, start: i + head, end: i + min(n, w.source.count - i)))
            if n > w.source.count - i { break }
            i += n
        }
        return boxes
    }
    /// The same place in a part of the file, and what is there.
    func load(_ w: inout MediaWindow) -> (bytes: [UInt8], box: Box) { let (bytes, r) = w.take(start..<end); return (bytes, Box(name: name, start: r.lowerBound, end: r.upperBound)) }
    /// Those within this one, after `skip` bytes.
    func boxes(_ d: RawSpan, skip: Int = 0) -> [Box] { start + skip <= end ? Box.all(d, start + skip..<end) : [] }
}
extension [Box] {
    subscript(_ name: FourLetters) -> Box? { first { $0.name == name } }
}

extension RawSpan {
    /// A copy of a part.
    func array(_ r: Range<Int>) -> [UInt8] {
        let r = r.clamped(to: 0..<byteCount)
        return [UInt8](count: r.count) { load(fromByteOffset: r.lowerBound + $0, as: UInt8.self) }
    }
}
extension [UInt8] {
    init(count n: Int, _ value: (Int) -> UInt8) { self = (0..<n).map(value) }
}
