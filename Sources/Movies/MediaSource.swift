// Movies/MediaSource.swift
// Where the bytes of a film come from: from memory, or piece by piece from wherever they are.

/// The bytes of a file, of which only those are read that are needed.
///
/// A film of many gigabytes takes no more memory than its index, and the pictures that are being made:
///
///     let source = MediaSource(count: size) { range in read(file, range) }
///     let movie = try Movie(source)
///     var film = try FilmReader(source)
///
/// Everything that reads films or sound takes one of these, or an array with all of a file.
public struct MediaSource: Sendable {
    /// How many bytes there are.
    public let count: Int
    private let all: [UInt8]
    private let read: (@Sendable (Range<Int>) -> [UInt8])?

    /// All of a file, which isn't copied.
    public init(_ data: [UInt8]) { count = data.count; all = data; read = nil }
    /// A file that is read in pieces.
    /// - Parameters:
    ///   - count: How long it is.
    ///   - read: Returns the bytes of a range, or fewer if there are no more. It is called from several tasks at the same time when films and
    ///     sound are played together, and they wait for it.
    public init(count: Int, read: @escaping @Sendable (Range<Int>) -> [UInt8]) { self.count = max(count, 0); all = []; self.read = read }

    /// The bytes of a range, as far as there are any.
    public subscript(_ range: Range<Int>) -> [UInt8] {
        let r = range.clamped(to: 0..<count)
        if r.isEmpty { return [] }
        return read.map { $0(r) } ?? Array(all[r])
    }
    /// All bytes.
    public var bytes: [UInt8] { read.map { $0(0..<count) } ?? all }
    /// Whether nothing has to be read.
    public var isInMemory: Bool { read == nil }
}

/// A part of a source, which goes along with whoever reads it from one end to the other.
public struct MediaWindow: Sendable {
    public let source: MediaSource
    /// How much is read at least, so that small pieces next to each other are read together.
    private let size: Int
    private var bytes: [UInt8], start = 0

    public init(_ source: MediaSource, size: Int = 0) { self.source = source; self.size = size; bytes = source.isInMemory ? source.bytes : [] }

    /// Bytes that a range is in. At the end there may be fewer.
    /// - Returns: The bytes, and where in them the range is.
    public mutating func take(_ range: Range<Int>) -> (bytes: [UInt8], range: Range<Int>) {
        let r = range.clamped(to: 0..<source.count)
        if !source.isInMemory, r.lowerBound < start || r.upperBound > start + bytes.count {
            // What was there before isn't kept while more is read.
            bytes = []
            start = r.lowerBound; bytes = source[r.lowerBound..<max(r.upperBound, min(r.lowerBound + size, source.count))]
        }
        return (bytes, (r.lowerBound - start..<r.upperBound - start).clamped(to: 0..<bytes.count))
    }
}
