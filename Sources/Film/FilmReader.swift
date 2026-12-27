// Film/FilmReader.swift
// The pictures of a film, one after the other or from any time on.

public import MediaBits
public import Movies

/// Decodes the pictures of a film in the order in which they are shown.
public struct FilmReader: ~Copyable {
    private let data: [UInt8]
    public let track: MovieTrack
    private var decoder: H264Decoder
    private var nextSample = 0, from = Int.min

    /// - Parameter data: The whole file that the track is from.
    public init(_ data: [UInt8], _ track: MovieTrack) throws(MediaError) {
        self.data = data; self.track = track
        guard track.codec == "avc1" || track.codec == "avc3" else { throw .unsupported }
        decoder = try H264Decoder(configuration: track.configuration.span.bytes)
    }
    /// A file with nothing but one film in it, or the first one of others.
    public init(_ data: [UInt8]) throws(MediaError) {
        guard Movie.canRead(data.span), let t = try Movie(data.span).tracks.first(where: { $0.kind == .picture }) else { throw .unsupported }
        try self.init(data, t)
    }
    /// Goes on with the picture that is seen at a time, in units of the track.
    public mutating func seek(to time: Int) {
        decoder.restart()
        nextSample = track.key(before: time); from = time
    }
    /// The next picture, or nothing at the end.
    public mutating func next() throws(MediaError) -> Picture? {
        while true {
            if let p = decoder.next() { if p.time >= from { return p } else { continue } }
            if nextSample > track.samples.count { return nil }
            if nextSample == track.samples.count { decoder.end(); nextSample += 1; continue }
            let s = track.samples[nextSample], d = data.span.bytes
            nextSample += 1
            guard s.offset >= 0, s.size >= 0, s.offset + s.size <= d.byteCount else { continue }
            try decoder.decode(d.extracting(s.offset..<s.offset + s.size), time: s.shown)
        }
    }
}
