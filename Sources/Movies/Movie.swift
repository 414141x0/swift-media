// Movies/Movie.swift
// What tracks a film has, and where the samples of each are in the file. This is how MP4 and QuickTime files say it.

public import MediaBits

/// A piece of a track: one picture, or some sound.
public struct MovieSample: Sendable, Equatable {
    public var offset: Int, size: Int
    /// When it is decoded, in the units of its track.
    public var time: Int
    /// When it is shown.
    public var shown: Int
    public var duration: Int
    /// Whether it can be decoded without those before it.
    public var isKey: Bool
    public init(offset: Int, size: Int, time: Int, shown: Int, duration: Int, isKey: Bool) {
        self.offset = offset; self.size = size; self.time = time; self.shown = shown; self.duration = duration; self.isKey = isKey
    }
}

public struct MovieTrack: Sendable {
    public enum Kind: Sendable { case picture, sound, text, other }
    public var number = 0, kind = Kind.other
    /// How it is coded, such as `avc1` or `mp4a`, and what a decoder has to know first.
    public var codec: FourLetters = "none", configuration: [UInt8] = []
    /// How many units of time there are in a second.
    public var scale = 0
    /// A code with three letters, such as `eng`.
    public var language = "und"
    public var isOn = true
    /// The size of pictures in the file, how large they are to be seen, and by how many quarter turns to the right.
    public var size = SIMD2<Int>.zero, shownSize = SIMD2<Double>.zero, quarterTurns = 0
    public var channels = 0, rate = 0, bits = 0
    /// Which part of the samples is meant to be seen or heard, as a time in the units of the track, and for how long.
    public var start = 0, length: Int?
    /// How many seconds the film goes on before it begins.
    public var delay = 0.0
    /// How many units at the end of the last sample of sound aren't to be heard.
    public var cut = 0
    /// In the order in which they are decoded.
    public var samples: [MovieSample] = []
    /// What there is to find them, if that is only done when it is their turn.
    var later: LaterSamples?
    public init() {}

    public var duration: Double {
        guard scale > 0 else { return 0 }
        if let later { return later.duration }
        let end = samples.reduce(0) { max($0, $1.shown + $1.duration) }
        return Double(length ?? end - start) / Double(scale)
    }
    /// The last sample from which a time can be reached by decoding on.
    public func key(before time: Int) -> Int { samples.lastIndex { $0.isKey && $0.shown <= time } ?? 0 }
}

public struct Movie: Sendable {
    /// When it is looked for where samples are.
    public enum Search: Sendable {
        /// At once, so that ``MovieTrack/samples`` has all of them.
        case now
        /// When it is their turn, for files that say so nowhere but among the samples themselves. Those are Matroska files, of which a large
        /// one would have to be read from one end to the other. All others have a list, which is read at once.
        case later
    }
    public var tracks: [MovieTrack] = []
    /// How long it is, in seconds.
    public var duration: Double { tracks.reduce(0) { max($0, $1.duration) } }
    /// Titles, names and such, by the name that the format has for them, such as `©nam` or `©ART`.
    public var titles: [(name: FourLetters, text: String)] = []
    /// The picture of an album, as a JPEG or PNG file.
    public var cover: [UInt8]?

    /// Whether data looks like such a file.
    public static func canRead(_ d: borrowing Span<UInt8>) -> Bool {
        isMatroska(d) || d.count >= 12 && [[0x66, 0x74, 0x79, 0x70], [0x6D, 0x6F, 0x6F, 0x76], [0x77, 0x69, 0x64, 0x65], [0x6D, 0x64, 0x61, 0x74]].contains([d[4], d[5], d[6], d[7]])
    }

    /// Reads all but the samples themselves.
    public init(_ data: [UInt8]) throws(MediaError) { try self.init(MediaSource(data)) }
    /// Reads all but the samples themselves, and of a large file little more than that.
    public init(_ source: MediaSource, samples: Search = .now) throws(MediaError) {
        let head = source[0..<64]
        if Self.isMatroska(head.span) { self = try Movie(matroska: source, samples); return }
        var w = MediaWindow(source, size: 4096)
        let all = Box.all(&w)
        guard let (bytes, moov) = all["moov"]?.load(&w) else { throw .unsupported }
        let d = bytes.span.bytes, boxes = moov.boxes(d)
        var scale = 1000
        if let m = boxes["mvhd"] { var f = Fields(d, at: m.start); let isLong = f.take(1) == 1; f.skip(3 + (isLong ? 16 : 8)); scale = max(f.take(4), 1) }
        for t in boxes where t.name == "trak" { if let t = MovieTrack(d, t, scale, source.count) { tracks.append(t) } }
        // Films that are sent in pieces have the rest of the samples next to them.
        if let more = boxes["mvex"]?.boxes(d) {
            for m in all where m.name == "moof" { let (bytes, box) = m.load(&w); readPiece(bytes.span.bytes, box, m.start - box.start, more, d) }
        }
        if let udta = boxes["udta"]?.boxes(d) ?? boxes["meta"].map({ [$0] }), let meta = udta["meta"], let list = (meta.boxes(d, skip: 4)["ilst"] ?? meta.boxes(d)["ilst"]) { readTitles(d, list) }
        if tracks.isEmpty { throw .damaged }
    }
    private mutating func readTitles(_ d: RawSpan, _ list: Box) {
        for b in list.boxes(d) {
            if b.name == "----" {
                // How much a coder has put before and after the sound, in text with numbers of base 16.
                let parts = b.boxes(d)
                guard let n = parts["name"], let v = parts["data"], String(decoding: d.array(n.start + 4..<n.end), as: UTF8.self) == "iTunSMPB" else { continue }
                let numbers = d.array(v.start + 8..<v.end).split(separator: 32).map { $0.reduce(0) { $0 << 4 | Int($1 > 57 ? $1 & 15 + 9 : $1 & 15) } }
                if numbers.count > 3 { for i in tracks.indices where tracks[i].kind == .sound && tracks[i].length == nil { tracks[i].start = numbers[1]; tracks[i].length = numbers[3] } }
                continue
            }
            guard let v = b.boxes(d)["data"], v.end - v.start >= 8 else { continue }
            var f = Fields(d, at: v.start)
            let kind = f.take(4), value = d.array(v.start + 8..<v.end)
            if b.name == "covr" { cover = value } else if kind == 1 { titles.append((b.name, String(decoding: value, as: UTF8.self))) }
        }
    }
    /// - Parameters:
    ///   - place: Where in the file `d` begins.
    ///   - more: What holds for all pieces, which is in `head`.
    private mutating func readPiece(_ d: RawSpan, _ m: Box, _ place: Int, _ more: [Box], _ head: RawSpan) {
        var next = 0
        for t in m.boxes(d) where t.name == "traf" {
            let boxes = t.boxes(d)
            guard let h = boxes["tfhd"] else { continue }
            var f = Fields(d, at: h.start)
            let flags = f.take(4), number = f.take(4)
            guard let k = tracks.firstIndex(where: { $0.number == number }) else { continue }
            var duration = 0, size = 0, bits = 0
            for x in more where x.name == "trex" { var f = Fields(head, at: x.start + 4); if f.take(4) == number { f.skip(4); duration = f.take(4); size = f.take(4); bits = f.take(4) } }
            // Places count from where the box around all of this begins.
            let box = place + m.start - 8
            var base = flags & 1 != 0 ? f.take(8) : flags & 0x20000 != 0 || next == 0 ? box : next
            if flags & 2 != 0 { f.skip(4) }
            if flags & 8 != 0 { duration = f.take(4) }
            if flags & 16 != 0 { size = f.take(4) }
            if flags & 32 != 0 { bits = f.take(4) }
            var time = tracks[k].samples.last.map { $0.time + $0.duration } ?? 0
            if let b = boxes["tfdt"] { var f = Fields(d, at: b.start); time = f.take(4) >> 24 == 1 ? f.take(8) : f.take(4) }
            for r in boxes where r.name == "trun" {
                var f = Fields(d, at: r.start)
                let flags = f.take(4), n = f.take(4), isNew = flags >> 24 == 1
                if flags & 1 != 0 { base = (base == next && next != 0 ? base : base) + f.signed(4) }
                let first = flags & 4 != 0 ? f.take(4) : nil
                guard n <= (r.end - r.start) / max(4 * (flags >> 8 & 15).nonzeroBitCount, 1) || flags >> 8 & 15 == 0 && n < 1 << 20 else { break }
                for i in 0..<n {
                    let l = flags & 0x100 != 0 ? f.take(4) : duration, s = flags & 0x200 != 0 ? f.take(4) : size, b = flags & 0x400 != 0 ? f.take(4) : i == 0 ? first ?? bits : bits
                    let shift = flags & 0x800 != 0 ? isNew ? f.signed(4) : f.take(4) : 0
                    tracks[k].samples.append(MovieSample(offset: base, size: s, time: time, shown: time + shift, duration: l, isKey: b & 0x1_0000 == 0))
                    base += s; time += l
                }
                next = base
            }
        }
    }
}

extension MovieTrack {
    /// Nothing if a part that is needed isn't there.
    init?(_ d: RawSpan, _ trak: Box, _ movieScale: Int, _ size: Int) {
        let boxes = trak.boxes(d)
        guard let mdia = boxes["mdia"]?.boxes(d), let mdhd = mdia["mdhd"], let hdlr = mdia["hdlr"], let stbl = mdia["minf"]?.boxes(d)["stbl"]?.boxes(d) else { return nil }
        if let h = boxes["tkhd"] {
            var f = Fields(d, at: h.start)
            let isLong = f.take(1) == 1
            isOn = f.take(3) & 1 != 0
            f.skip(isLong ? 16 : 8); number = f.take(4); f.skip(isLong ? 28 : 24)
            let m = (0..<9).map { _ in f.signed(4) }
            // A turn is what isn't 0 in the matrix.
            quarterTurns = m[0] == 0 && m[1] > 0 ? 1 : m[0] < 0 && m[1] == 0 ? 2 : m[0] == 0 && m[1] < 0 ? 3 : 0
            shownSize = SIMD2(Double(f.take(4)) / 65536, Double(f.take(4)) / 65536)
        }
        var f = Fields(d, at: mdhd.start)
        let isLong = f.take(1) == 1
        f.skip(3 + (isLong ? 16 : 8)); scale = f.take(4); f.skip(isLong ? 8 : 4)
        let l = f.take(2)
        if l >= 0x400, l < 0x7FFF { language = String(decoding: [10, 5, 0].map { UInt8(l >> $0 & 31) + 0x60 }, as: UTF8.self) }
        f = Fields(d, at: hdlr.start + 8)
        kind = switch f.name() { case "vide": .picture; case "soun": .sound; case "text", "sbtl", "subt", "clcp": .text; default: .other }
        if let e = boxes["edts"]?.boxes(d)["elst"] {
            var f = Fields(d, at: e.start)
            let isLong = f.take(4) >> 24 == 1, n = f.take(4)
            // Only one part that is shown, perhaps after a pause, is understood.
            for _ in 0..<min(n, 8) {
                let l = isLong ? f.take(8) : f.take(4), at = isLong ? f.signed(8) : f.signed(4)
                f.skip(4)
                if at == -1 { delay += Double(l) / Double(max(movieScale, 1)) }
                if at >= 0 { start = at; length = l > 0 ? (l * max(scale, 1) + movieScale / 2) / movieScale : nil; break }
            }
        }
        if let s = stbl["stsd"], let first = s.boxes(d, skip: 8).first { codec = first.name; readKind(d, first) }
        readPlaces(d, stbl, size)
    }
    private mutating func readKind(_ d: RawSpan, _ b: Box) {
        var f = Fields(d, at: b.start + 8)
        var skip = 8
        if kind == .picture { f.skip(16); size = SIMD2(f.take(2), f.take(2)); skip = 78 }
        if kind == .sound {
            let version = f.take(2)
            f.skip(6); channels = f.take(2); bits = f.take(2); f.skip(4); rate = f.take(4) >> 16
            skip = version == 1 ? 44 : 28
            if version == 2 {
                f.skip(4)
                let r = Double(bitPattern: UInt64(bitPattern: Int64(f.take(8))))
                rate = 1...1e6 ~= r ? Int(r) : 0; channels = f.take(4); f.skip(4); bits = f.take(4)
                skip = 64
            }
        }
        var inner = b.boxes(d, skip: skip)
        if let w = inner["wave"] { inner += w.boxes(d) }
        for name: FourLetters in ["avcC", "hvcC", "esds", "alac", "dfLa", "dOps", "av1C", "vpcC"] { if let c = inner[name] { configuration = d.array(c.start..<c.end); break } }
        if let c = inner["enda"], d.array(c.start..<c.end).last == 1 { configuration = [1] }
    }
    private mutating func readPlaces(_ d: RawSpan, _ stbl: [Box], _ size: Int) {
        guard let sizes = stbl["stsz"] ?? stbl["stz2"], let chunks = stbl["stco"] ?? stbl["co64"], let map = stbl["stsc"], let times = stbl["stts"] else { return }
        var z = Fields(d, at: sizes.start + 4)
        let one = sizes.name == "stsz" ? z.take(4) : 0, width = sizes.name == "stsz" ? 32 : z.take(4) & 255, count = z.take(4)
        // No more than there is room for, whatever the file says.
        guard one > 0 ? count <= size : count * width <= (sizes.end - z.position) * 8 else { return }
        samples.reserveCapacity(count)
        var t = Fields(d, at: times.start + 8), sameTime = 0, duration = 0, time = 0
        var bits = Bits(d, at: z.position * 8)
        var c = Fields(d, at: chunks.start + 4), m = Fields(d, at: map.start + 4)
        let chunkCount = c.take(4), wide = chunks.name == "co64" ? 8 : 4
        var maps = m.take(4), perChunk = 0, nextMap = maps > 0 ? m.take(4) : .max
        for k in 1...max(chunkCount, 1) where k <= chunkCount && samples.count < count && !c.isShort {
            if k == nextMap { perChunk = m.take(4); m.skip(4); maps -= 1; nextMap = maps > 0 ? m.take(4) : .max }
            var at = c.take(wide)
            for _ in 0..<perChunk where samples.count < count {
                let n = one > 0 ? one : bits.take(width)
                while sameTime == 0, t.position + 8 <= times.end { sameTime = t.take(4); duration = t.take(4) }
                samples.append(MovieSample(offset: at, size: n, time: time, shown: time, duration: duration, isKey: true))
                at += n; time += duration; sameTime -= sameTime > 0 ? 1 : 0
            }
        }
        if let b = stbl["ctts"] {
            var f = Fields(d, at: b.start + 8), i = 0
            while f.position + 8 <= b.end, i < samples.count { let n = f.take(4), shift = f.signed(4); for _ in 0..<min(n, samples.count - i) { samples[i].shown += shift; i += 1 } }
        }
        if let b = stbl["stss"] {
            for i in samples.indices { samples[i].isKey = false }
            var f = Fields(d, at: b.start + 8)
            while f.position + 4 <= b.end { let i = f.take(4) - 1; if samples.indices ~= i { samples[i].isKey = true } }
        }
    }
}
