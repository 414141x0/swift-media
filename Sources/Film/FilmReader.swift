// Film/FilmReader.swift
// The pictures of a film, one after the other or from any time on.

public import MediaBits
public import Movies

/// Decodes the pictures of a film in the order in which they are shown.
public struct FilmReader: ~Copyable {
    private let data: [UInt8]
    /// Where the film comes from, unless a file has nothing else in it.
    public let track: MovieTrack?
    /// One of both.
    private var plain: H264Decoder?, wide: HEVCDecoder?
    /// What is decoded at once, if there is no track.
    private let units: [Range<Int>]
    private var nextSample = 0, from = Int.min, shown = 0

    /// - Parameters:
    ///   - data: The whole file.
    ///   - track: The film that is wanted. Without it, that is the first one, or all of a file that has nothing but one in it.
    public init(_ data: [UInt8], _ track: MovieTrack? = nil) throws(MediaError) {
        var track = track, plain: H264Decoder?, wide: HEVCDecoder?, units: [Range<Int>] = []
        if track == nil, Movie.canRead(data.span) { track = try Self.first(data) }
        if let track {
            switch track.codec {
            case "avc1", "avc3": plain = try H264Decoder(configuration: track.configuration.span.bytes)
            case "hvc1", "hev1": wide = try HEVCDecoder(configuration: track.configuration.span.bytes)
            default: throw .unsupported
            }
        } else {
            guard data.count > 5, data[0] == 0, data[1] == 0, data[2] == 1 || data[2] == 0 && data[3] == 1 else { throw .unsupported }
            units = Unit.ranges(data.span.bytes, size: 0)
            // The first unit of the newer kind says so with two bytes that the older one never has.
            if let u = units.first, u.count > 2, [0x40, 0x42, 0x44, 0x46, 0x4E].contains(data[u.lowerBound]), data[u.lowerBound + 1] & 0xF8 == 0 { wide = HEVCDecoder() } else { plain = H264Decoder() }
        }
        self.data = data; self.track = track; self.units = units; self.plain = plain; self.wide = wide
    }
    private static func first(_ data: [UInt8]) throws(MediaError) -> MovieTrack {
        guard let t = try Movie(data.span).tracks.first(where: { $0.kind == .picture }) else { throw .unsupported }
        return t
    }
    /// Goes on with the picture that is seen at a time, in units of the track. A film without one can only begin again.
    public mutating func seek(to time: Int) {
        if plain != nil { plain!.restart() } else { wide!.restart() }
        nextSample = track?.key(before: time) ?? 0; from = time; shown = 0
    }
    /// The next picture, or nothing at the end.
    public mutating func next() throws(MediaError) -> Picture? {
        while true {
            if var p = plain != nil ? plain!.next() : wide!.next() {
                if track == nil { p.time = shown; shown += 1 }
                if p.time >= from { return p } else { continue }
            }
            let count = track?.samples.count ?? units.count
            if nextSample > count { return nil }
            defer { nextSample += 1 }
            if nextSample == count { if plain != nil { plain!.end() } else { wide!.end() }; continue }
            let d = data.span.bytes
            guard let track else {
                let u = d.extracting(units[nextSample])
                if plain != nil { try plain!.decode(unit: u, time: 0) } else { try wide!.decode(unit: u, time: 0) }
                continue
            }
            let s = track.samples[nextSample]
            guard s.offset >= 0, s.size >= 0, s.offset + s.size <= d.byteCount else { continue }
            let u = d.extracting(s.offset..<s.offset + s.size)
            if plain != nil { try plain!.decode(u, time: s.shown) } else { try wide!.decode(u, time: s.shown) }
        }
    }
}
