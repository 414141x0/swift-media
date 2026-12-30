// Movies/MovieSamples.swift
// The samples of a track, one after the other.

/// Hands out the samples of a track in the order in which they are decoded, whether it is known where they are or not yet.
///
///     var samples = MovieSamples(track, in: source)
///     samples.seek(to: 90 * track.scale)
///     while let s = samples.next() { decode(source[s.offset..<s.offset + s.size]) }
public struct MovieSamples: Sendable {
    /// What of a film is wanted when it goes to a time.
    public enum Place: Sendable {
        /// The pictures that begin at that time or later.
        case from
        /// The picture that is seen at that time, and those after it.
        case during
        /// The last picture before that time which needs no others, and those after it.
        case near
    }
    private var all: [MovieSample], at = 0
    private var walk: MatroskaWalk?
    private let later: LaterSamples?

    /// - Parameter source: The file that the track is of.
    public init(_ track: MovieTrack, in source: MediaSource) {
        all = track.samples; later = track.later
        walk = later.map { MatroskaWalk($0, source) }
    }

    public mutating func next() -> MovieSample? {
        if at == all.count {
            guard walk != nil else { return nil }
            all = walk!.next(); at = 0
            if all.isEmpty { return nil }
        }
        defer { at += 1 }
        return all[at]
    }
    /// Goes to the last sample from which a time can be reached by decoding on.
    /// - Returns: The time from which on samples are wanted.
    @discardableResult public mutating func seek(to time: Int, _ place: Place = .from) -> Int {
        if let later {
            walk!.seek(later.place(before: time))
            all = []
            // Pictures come in another order than they are seen, but never more than 16 of them before their turn.
            var after = 0
            while after < 17 {
                let more = walk!.next()
                if more.isEmpty { break }
                for s in more where s.shown > time { after += 1 }
                all += more
                // What comes before a key isn't needed any more.
                if let k = all.lastIndex(where: { $0.isKey && $0.shown <= time }), k > 0 { all.removeFirst(k) }
            }
            at = 0
        }
        at = all.lastIndex { $0.isKey && $0.shown <= time } ?? 0
        guard at < all.count else { return time }
        let first = all[at].shown
        return switch place {
        case .from: time
        case .near: first
        case .during: all.reduce(first) { $1.shown <= time ? max($0, $1.shown) : $0 }
        }
    }
}

extension MovieTrack {
    /// Whether ``samples`` is empty because nobody has looked for them. ``MovieSamples`` finds them when it is their turn.
    public var isReadLater: Bool { later != nil }
    /// How many pictures there are in a second, or 0 if that isn't known.
    public var picturesPerSecond: Double {
        if let later { return later.picturesPerSecond }
        return duration > 0 ? Double(samples.count) / duration : 0
    }
    /// The same track with all of its samples, which can mean that a large file is read from one end to the other.
    public func withSamples(in source: MediaSource) -> MovieTrack { later.map { $0.all(in: source) } ?? self }
}
