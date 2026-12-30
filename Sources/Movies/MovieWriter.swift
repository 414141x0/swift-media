// Movies/MovieWriter.swift
// Puts tracks together as an MP4 file (ISO/IEC 14496-12 and -14).

/// Makes a file of tracks, which can be new ones or those of other files: nothing is coded again.
///
///     var writer = MovieWriter()
///     for t in try Movie(old).tracks where t.language == "eng" { writer.add(t, from: old) }
///     let new = writer.file()
public struct MovieWriter: Sendable {
    private var tracks: [(track: MovieTrack, source: MediaSource)] = []
    /// Titles, names and such, by the name that the format has for them, such as `©nam` or `©ART`.
    public var titles: [(name: FourLetters, text: String)] = []
    /// The picture of an album, as a JPEG or PNG file.
    public var cover: [UInt8]?
    public init() {}

    /// - Parameter data: Where the samples of the track are.
    public mutating func add(_ track: MovieTrack, from data: [UInt8]) { add(track, from: MediaSource(data)) }
    public mutating func add(_ track: MovieTrack, from source: MediaSource) { tracks.append((track, source)) }

    /// Some samples of a track that are next to each other.
    private struct Chunk { var track: Int, samples: Range<Int>, start: Double, offset = 0 }

    /// The file. All that has to be known comes first, so it can be played while the rest is still on its way.
    public func file() -> [UInt8] {
        // Half a second of each, by turns, so that nobody has to look far for what belongs together.
        var chunks: [Chunk] = [], size = 0
        for (k, t) in tracks.enumerated() {
            let scale = Double(max(t.track.scale, 1)), all = t.track.samples
            var i = 0
            while i < all.count {
                var n = i + 1
                while n < all.count, Double(all[n].time - all[i].time) < scale / 2 { n += 1 }
                chunks.append(Chunk(track: k, samples: i..<n, start: Double(all[i].time) / scale))
                i = n
            }
            size += all.reduce(0) { $0 + $1.size }
        }
        chunks.sort { ($0.start, $0.track) < ($1.start, $1.track) }
        let isLong = size > 0xF000_0000
        var at = 0
        for i in chunks.indices { chunks[i].offset = at; at += tracks[chunks[i].track].track.samples[chunks[i].samples].reduce(0) { $0 + $1.size } }

        var out = BoxWriter()
        out.box("ftyp") { $0.name("isom"); $0.put(512, 4); for n: FourLetters in ["isom", "iso2", "mp41"] { $0.name(n) } }
        // Where samples are depends on how long the head is, which doesn't depend on where they are.
        let head = headBox(chunks, isLong, 0).count, first = out.bytes.count + head + (isLong ? 16 : 8)
        out.bytes += headBox(chunks, isLong, first)
        out.bytes.reserveCapacity(first + size)
        if isLong { out.put(1, 4); out.name("mdat"); out.put(size + 16, 8) } else { out.put(size + 8, 4); out.name("mdat") }
        for c in chunks {
            let t = tracks[c.track]
            for s in t.track.samples[c.samples] {
                let part = t.source[s.offset..<s.offset + s.size]
                out.bytes += part
                // What is missing leaves a gap, and nothing after it moves.
                if part.count < s.size { out.zeros(s.size - part.count) }
            }
        }
        return out.bytes
    }
    private func headBox(_ chunks: [Chunk], _ isLong: Bool, _ first: Int) -> [UInt8] {
        var out = BoxWriter()
        // Units of time in which sound ends exactly where it does.
        let units = tracks.first { $0.track.kind == .sound && $0.track.scale > 0 }?.track.scale ?? 1000
        let length = tracks.reduce(0) { max($0, $1.track.delay + $1.track.duration) }
        out.box("moov") { b in
            b.full("mvhd", 1) {
                $0.zeros(16); $0.put(units, 4); $0.put(Int((length * Double(units)).rounded()), 8); $0.put(0x1_0000, 4); $0.put(0x100, 2); $0.zeros(10)
                $0.matrix(0, .zero); $0.zeros(24); $0.put(tracks.count + 1, 4)
            }
            for (k, t) in tracks.enumerated() { b.track(t.track, k + 1, units, chunks.filter { $0.track == k }.map { ($0.samples, first + $0.offset) }, isLong) }
            if titles.isEmpty, cover == nil { return }
            b.box("udta") {
                $0.full("meta") {
                    $0.full("hdlr") { $0.zeros(4); $0.name("mdir"); $0.name("appl"); $0.zeros(9) }
                    $0.box("ilst") { b in
                        for t in titles { b.box(t.name) { $0.box("data") { $0.put(1, 4); $0.zeros(4); $0.bytes += t.text.utf8 } } }
                        if let cover { b.box("covr") { $0.box("data") { $0.put(cover.first == 0xFF ? 13 : 14, 4); $0.zeros(4); $0.bytes += cover } } }
                    }
                }
            }
        }
        return out.bytes
    }
}

/// Writes boxes, each of which says how long it is and what is in it.
private struct BoxWriter {
    var bytes: [UInt8] = []

    /// The lowest `n` bytes of a number, the highest first.
    mutating func put(_ v: Int, _ n: Int) { for k in 0..<n { bytes.append(UInt8(truncatingIfNeeded: v >> (8 * (n - 1 - k)))) } }
    mutating func zeros(_ n: Int) { for _ in 0..<n { bytes.append(0) } }
    mutating func name(_ n: FourLetters) { put(Int(n.value), 4) }
    mutating func box(_ n: FourLetters, _ body: (inout BoxWriter) -> Void) {
        let at = bytes.count
        put(0, 4); name(n); body(&self)
        let size = bytes.count - at
        for k in 0..<4 { bytes[at + k] = UInt8(truncatingIfNeeded: size >> (24 - 8 * k)) }
    }
    /// One that also has a version and flags.
    mutating func full(_ n: FourLetters, _ version: Int = 0, flags: Int = 0, _ body: (inout BoxWriter) -> Void) { box(n) { $0.put(version << 24 | flags, 4); body(&$0) } }
    /// How a picture is turned, by quarters to the right.
    mutating func matrix(_ turns: Int, _ size: SIMD2<Double>) {
        let one = 0x1_0000, w = Int(size.x * 65536), h = Int(size.y * 65536)
        let m = switch turns & 3 { case 1: [0, one, -one, 0, h, 0]; case 2: [-one, 0, 0, -one, w, h]; case 3: [0, -one, one, 0, 0, w]; default: [one, 0, 0, one, 0, 0] }
        for k in 0..<3 { if k < 2 { put(m[k * 2], 4); put(m[k * 2 + 1], 4); put(0, 4) } else { put(m[4], 4); put(m[5], 4); put(0x4000_0000, 4) } }
    }

    mutating func track(_ t: MovieTrack, _ number: Int, _ units: Int, _ chunks: [(samples: Range<Int>, offset: Int)], _ isLong: Bool) {
        let scale = max(t.scale, 1), all = t.samples, end = all.last.map { $0.time + $0.duration } ?? 0
        box("trak") { b in
            b.full("tkhd", 1, flags: t.isOn ? 7 : 6) {
                $0.zeros(16); $0.put(number, 4); $0.zeros(4); $0.put(Int(((t.delay + t.duration) * Double(units)).rounded()), 8); $0.zeros(12)
                $0.put(t.kind == .sound ? 0x100 : 0, 2); $0.zeros(2); $0.matrix(t.quarterTurns, t.shownSize)
                $0.put(Int(t.shownSize.x * 65536), 4); $0.put(Int(t.shownSize.y * 65536), 4)
            }
            if t.start != 0 || t.length != nil || t.delay > 0 {
                b.box("edts") {
                    $0.full("elst", 1) {
                        $0.put(t.delay > 0 ? 2 : 1, 4)
                        if t.delay > 0 { $0.put(Int((t.delay * Double(units)).rounded()), 8); $0.put(-1, 8); $0.put(0x1_0000, 4) }
                        $0.put(Int((t.duration * Double(units)).rounded()), 8); $0.put(t.start, 8); $0.put(0x1_0000, 4)
                    }
                }
            }
            b.box("mdia") {
                let letters = Array(t.language.utf8)
                $0.full("mdhd", 1) { $0.zeros(16); $0.put(scale, 4); $0.put(end, 8); $0.put(letters.count == 3 ? letters.reduce(0) { $0 << 5 | Int($1) & 31 } : 0x55C4, 2); $0.zeros(2) }
                let what: FourLetters = switch t.kind { case .picture: "vide"; case .sound: "soun"; case .text: "text"; case .other: "meta" }
                $0.full("hdlr") { $0.zeros(4); $0.name(what); $0.zeros(13) }
                $0.box("minf") {
                    switch t.kind {
                    case .picture: $0.full("vmhd", flags: 1) { $0.zeros(8) }
                    case .sound: $0.full("smhd") { $0.zeros(4) }
                    default: $0.full("nmhd") { _ in }
                    }
                    $0.box("dinf") { $0.full("dref") { $0.put(1, 4); $0.full("url ", flags: 1) { _ in } } }
                    $0.box("stbl") { $0.samples(t, all, chunks, isLong) }
                }
            }
        }
    }
    private mutating func samples(_ t: MovieTrack, _ all: [MovieSample], _ chunks: [(samples: Range<Int>, offset: Int)], _ isLong: Bool) {
        full("stsd") { $0.put(1, 4); $0.box(t.codec) { $0.kind(t) } }
        /// The same number many times is written once.
        func runs(_ v: (MovieSample) -> Int) -> [(count: Int, value: Int)] {
            var r: [(count: Int, value: Int)] = []
            for s in all { let v = v(s); if let l = r.last, l.value == v { r[r.count - 1].count += 1 } else { r.append((1, v)) } }
            return r
        }
        func put(_ r: [(count: Int, value: Int)], _ b: inout BoxWriter) { b.put(r.count, 4); for r in r { b.put(r.count, 4); b.put(r.value, 4) } }
        full("stts") { put(runs { $0.duration }, &$0) }
        if all.contains(where: { $0.shown != $0.time }) { full("ctts", 1) { put(runs { $0.shown - $0.time }, &$0) } }
        if all.contains(where: { !$0.isKey }) { full("stss") { b in let keys = all.indices.filter { all[$0].isKey }; b.put(keys.count, 4); for k in keys { b.put(k + 1, 4) } } }
        full("stsz") { b in
            let one = all.first?.size ?? 0, isSame = all.allSatisfy { $0.size == one }
            b.put(isSame ? one : 0, 4); b.put(all.count, 4)
            if !isSame { for s in all { b.put(s.size, 4) } }
        }
        full("stsc") { b in
            let firsts = chunks.indices.filter { $0 == 0 || chunks[$0].samples.count != chunks[$0 - 1].samples.count }
            b.put(firsts.count, 4)
            for k in firsts { b.put(k + 1, 4); b.put(chunks[k].samples.count, 4); b.put(1, 4) }
        }
        full(isLong ? "co64" : "stco") { b in b.put(chunks.count, 4); for c in chunks { b.put(c.offset, isLong ? 8 : 4) } }
    }
    /// How samples are coded.
    private mutating func kind(_ t: MovieTrack) {
        zeros(6); put(1, 2)
        switch t.kind {
        case .picture: zeros(16); put(t.size.x, 2); put(t.size.y, 2); put(0x48_0000, 4); put(0x48_0000, 4); zeros(4); put(1, 2); zeros(32); put(24, 2); put(-1, 2)
        case .sound: zeros(8); put(t.channels, 2); put(t.bits > 0 ? t.bits : 16, 2); zeros(4); put(t.rate < 65536 ? t.rate : 0, 2); zeros(2)
        default: break
        }
        let names: [(FourLetters, FourLetters)] = [("avc1", "avcC"), ("avc3", "avcC"), ("hvc1", "hvcC"), ("hev1", "hvcC"), ("av01", "av1C"), ("vp09", "vpcC"), ("vp08", "vpcC"), ("mp4a", "esds"), ("alac", "alac"), ("fLaC", "dfLa"), ("Opus", "dOps")]
        if let n = names.first(where: { $0.0 == t.codec })?.1, !t.configuration.isEmpty { box(n) { $0.bytes += t.configuration } }
    }
}
