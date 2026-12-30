// Film/FilmReader.swift
// The pictures of a film, one after the other or from any time on.

public import MediaBits
public import Movies
import _Concurrency

/// Decodes the pictures of a film in the order in which they are shown.
public struct FilmReader: ~Copyable {
    private var window: MediaWindow
    /// Where the film comes from, unless a file has nothing else in it.
    public let track: MovieTrack?
    private var decoder: FilmDecoder
    /// What is decoded at once, if there is no track.
    private let units: [Range<Int>]
    private var maker = FilmMaker()
    private var samples: MovieSamples?, nextUnit = 0, isEnd = false, from = Int.min, shown = 0

    /// - Parameters:
    ///   - data: The whole file.
    ///   - track: The film that is wanted. Without it, that is the first one, or all of a file that has nothing but one in it.
    public init(_ data: [UInt8], _ track: MovieTrack? = nil) throws(MediaError) { try self.init(MediaSource(data), track) }
    /// Reads each picture when it is its turn. Only a film that is in no file with tracks is read as a whole.
    /// - Parameters:
    ///   - source: The file.
    ///   - track: The film that is wanted, as above.
    public init(_ source: MediaSource, _ track: MovieTrack? = nil) throws(MediaError) {
        var track = track, decoder = FilmDecoder(), units: [Range<Int>] = []
        var window = MediaWindow(source)
        if track == nil, Movie.canRead(source[0..<64].span) { track = try Self.first(source) }
        if let track {
            switch track.codec {
            case "avc1", "avc3": decoder.h264 = try H264Decoder(configuration: track.configuration.span.bytes)
            case "hvc1", "hev1": decoder.hevc = try HEVCDecoder(configuration: track.configuration.span.bytes)
            case "vp08": decoder.vp8 = VP8Decoder()
            case "vp09": decoder.vp9 = VP9Decoder()
            case "av01": decoder.av1 = AV1Decoder()
            default: throw .unsupported
            }
        } else {
            let data = source.bytes
            window = MediaWindow(MediaSource(data))
            guard data.count > 5, data[0] == 0, data[1] == 0, data[2] == 1 || data[2] == 0 && data[3] == 1 else { throw .unsupported }
            units = Unit.ranges(data.span.bytes, size: 0)
            // The first unit of the newer kind says so with two bytes that the older one never has.
            if let u = units.first, u.count > 2, [0x40, 0x42, 0x44, 0x46, 0x4E].contains(data[u.lowerBound]), data[u.lowerBound + 1] & 0xF8 == 0 { decoder.hevc = HEVCDecoder() } else { decoder.h264 = H264Decoder() }
        }
        self.window = window; self.track = track; samples = track.map { MovieSamples($0, in: source) }; self.units = units; self.decoder = decoder
    }
    private static func first(_ source: MediaSource) throws(MediaError) -> MovieTrack {
        guard let t = try Movie(source, samples: .later).tracks.first(where: { $0.kind == .picture }) else { throw .unsupported }
        return t
    }
    /// Goes on with another picture. A film without a track can only begin again.
    /// - Parameters:
    ///   - time: In units of the track.
    ///   - place: Whether it is the picture that begins then, the one that is seen then, or one before it that is there faster.
    public mutating func seek(to time: Int, _ place: MovieSamples.Place = .from) {
        decoder.restart()
        from = samples?.seek(to: time, place) ?? time; nextUnit = 0; isEnd = false; shown = 0
    }
    /// The next picture, or nothing at the end.
    public mutating func next() throws(MediaError) -> Picture? {
        while true {
            let p = plan()
            while let j = nextJob() { maker.make(j) }
            if let p { return p }
            if try !readOn() { return nil }
        }
    }
    /// Makes the pictures that follow on several cores, and gives them away one after the other.
    ///
    /// Many are in work at the same time, each as far behind the ones it is made from as it has to be. While `body` takes its time, nothing
    /// more is begun than `ahead` pictures. What is damaged is left out, and only if nothing can be seen at all is there an error.
    /// - Parameters:
    ///   - workers: How many pictures are made at once.
    ///   - ahead: How many pictures can be waiting to be taken.
    ///   - body: Returns whether it wants more.
    public mutating func forEach(workers: Int = 8, ahead: Int? = nil, _ body: (Picture) async throws -> Bool) async throws {
        let queue = WorkQueue<FilmJob>(), most = ahead ?? workers + 2
        try await withThrowingDiscardingTaskGroup { group in
            for _ in 0..<max(workers, 1) {
                group.addTask {
                    var maker = FilmMaker()
                    while let j = await queue.next() { await maker.makeConcurrently(j, j.frame) }
                }
            }
            // The next pictures to be shown, of which the first ones may be done.
            var next: [Picture] = [], isEnd = false, first: MediaError?, count = 0, last = max(from, 1) - 1
            // Whoever stops early can go on with the picture after that.
            defer { if !isEnd || !next.isEmpty { seek(to: last + 1) } }
            do {
                while !Task.isCancelled {
                    while !isEnd, next.count < most {
                        if let p = plan() { next.append(p) } else {
                            do throws(MediaError) { if try !readOn() { isEnd = true } } catch { if first == nil { first = error } }
                        }
                        while let j = nextJob() { await queue.add(j) }
                    }
                    guard !next.isEmpty else { break }
                    let p = next.removeFirst()
                    last = p.time; count += 1
                    await p.frame.wait(for: p.frame.layout.count - 1)
                    if try await !body(p) { break }
                }
                if count == 0, let first { throw first }
            } catch { await queue.close(); throw error }
            await queue.close()
        }
    }

    private mutating func nextJob() -> FilmJob? { decoder.nextJob() }
    /// The next picture to be shown of those that were read. It may still have to be made.
    private mutating func plan() -> Picture? {
        while var p = decoder.next() {
            if track == nil { p.time = shown; shown += 1 }
            if p.time >= from { return p }
        }
        return nil
    }
    /// Reads what comes next. Returns false at the end.
    private mutating func readOn() throws(MediaError) -> Bool {
        if isEnd { return false }
        if samples == nil, nextUnit < units.count {
            let (data, r) = window.take(units[nextUnit])
            nextUnit += 1
            try decoder.decode(unit: r, of: data)
            return true
        }
        guard let s = samples?.next() else { isEnd = true; decoder.end(); return true }
        guard s.offset >= 0, s.size >= 0, s.offset <= window.source.count - s.size else { return true }
        let (data, r) = window.take(s.offset..<s.offset + s.size)
        if r.count == s.size { try decoder.decode(r, of: data, time: s.shown) }
        return true
    }
}

/// Finds out what there is to do for the pictures of any film. Exactly one of these is there.
struct FilmDecoder: ~Copyable {
    var h264: H264Decoder?, hevc: HEVCDecoder?, vp8: VP8Decoder?, vp9: VP9Decoder?, av1: AV1Decoder?

    mutating func restart() { h264?.restart(); hevc?.restart(); vp8?.restart(); vp9?.restart(); av1?.restart() }
    mutating func end() { h264?.end(); hevc?.end() }
    mutating func next() -> Picture? { h264 != nil ? h264!.next() : hevc != nil ? hevc!.next() : vp8 != nil ? vp8!.next() : vp9 != nil ? vp9!.next() : av1!.next() }
    mutating func nextJob() -> FilmJob? {
        if h264 != nil { return h264!.nextJob().map { .h264($0) } }
        if hevc != nil { return hevc!.nextJob().map { .hevc($0) } }
        if vp8 != nil { return vp8!.nextJob().map { .vp8($0) } }
        if vp9 != nil { return vp9!.nextJob().map { .vp9($0) } }
        return av1!.nextJob()
    }
    /// Reads what a file has for one time.
    mutating func decode(_ r: Range<Int>, of data: [UInt8], time: Int) throws(MediaError) {
        if h264 != nil { try h264!.decode(data.span.bytes.extracting(r), time: time) }
        else if hevc != nil { try hevc!.decode(data.span.bytes.extracting(r), time: time) }
        else if vp8 != nil { try vp8!.decode(data, r, time: time) }
        else if vp9 != nil { try vp9!.decode(data, r, time: time) }
        else { try av1!.decode(data, r, time: time) }
    }
    /// Reads a piece of a film that is in no file.
    mutating func decode(unit r: Range<Int>, of data: [UInt8]) throws(MediaError) {
        if h264 != nil { try h264!.decode(unit: data.span.bytes.extracting(r), time: 0) } else { try hevc!.decode(unit: data.span.bytes.extracting(r), time: 0) }
    }
}
