// Movies/Matroska.swift
// Matroska files, of which WebM is a kind: elements with a number for a name, in elements.

internal import MediaBits

/// Something with a number for a name, and where its contents are.
private struct Element {
    var name: UInt32, start: Int, end: Int
    /// Whether its length isn't known, as in films that are sent while they are made.
    var isOpen = false

    /// The one at `i`, which goes on behind it. Nothing at the end, or if it isn't one.
    static func next(_ d: RawSpan, _ i: inout Int, _ end: Int) -> Element? {
        guard i < end else { return nil }
        let first = d.load(fromByteOffset: i, as: UInt8.self), n = first.leadingZeroBitCount + 1
        guard n <= 4, i + n < end else { return nil }
        var name: UInt32 = 0
        for k in 0..<n { name = name << 8 | UInt32(d.load(fromByteOffset: i + k, as: UInt8.self)) }
        i += n
        guard let size = number(d, &i, end) else { return nil }
        let start = i
        if size < 0 { i = end; return Element(name: name, start: start, end: end, isOpen: true) }
        i = size > end - start ? end : start + size
        return Element(name: name, start: start, end: i)
    }
    /// A number that says itself how long it is, or -1 if all of its bits are set.
    static func number(_ d: RawSpan, _ i: inout Int, _ end: Int) -> Int? {
        guard i < end else { return nil }
        let first = d.load(fromByteOffset: i, as: UInt8.self), n = first.leadingZeroBitCount + 1
        guard n <= 8, i + n <= end else { return nil }
        var v = Int(first) & (0xFF >> n)
        for k in 1..<max(n, 1) where k < n { v = v << 8 | Int(d.load(fromByteOffset: i + k, as: UInt8.self)) }
        i += n
        return v == 1 << (7 * n) - 1 ? -1 : v
    }
    func forEach(_ d: RawSpan, _ body: (Element) -> Void) { var i = start; while let e = Element.next(d, &i, end) { body(e) } }

    // What it holds.
    func whole(_ d: RawSpan) -> Int { var f = Fields(d, at: start); return f.take(min(end - start, 8)) }
    func signed(_ d: RawSpan) -> Int { var f = Fields(d, at: start); let n = min(end - start, 8); return n == 0 ? 0 : f.signed(n) }
    func real(_ d: RawSpan) -> Double {
        let v = whole(d), r = end - start == 4 ? Double(Float(bitPattern: UInt32(truncatingIfNeeded: v))) : end - start == 8 ? Double(bitPattern: UInt64(bitPattern: Int64(v))) : 0
        return r.isFinite ? r : 0
    }
    func text(_ d: RawSpan) -> String { String(decoding: d.array(start..<end).prefix { $0 != 0 }, as: UTF8.self) }
}

/// What is said about a track before its samples come.
private struct Line {
    var track = MovieTrack(), name = "", nanoseconds = 0, delay = 0, isUsable = true
    /// How many nanoseconds at the end of the last sample aren't to be heard.
    var cut = 0

    init(_ d: RawSpan, _ e: Element) {
        var rate = 0.0, shown = SIMD2<Double>.zero, crop = SIMD2<Int>.zero, bits = 0, kind = 0
        e.forEach(d) { e in
            switch e.name {
            case 0xD7: track.number = e.whole(d)
            case 0x83: kind = e.whole(d)
            case 0x86: name = e.text(d)
            case 0x63A2: track.configuration = d.array(e.start..<e.end)
            case 0x23E383: nanoseconds = e.whole(d)
            case 0x56AA: delay = e.whole(d)
            case 0x22B59C: track.language = e.text(d)
            case 0x88: track.isOn = e.whole(d) != 0
            case 0xE0:
                e.forEach(d) { e in
                    switch e.name {
                    case 0xB0: track.size.x = e.whole(d)
                    case 0xBA: track.size.y = e.whole(d)
                    case 0x54B0: shown.x = Double(e.whole(d))
                    case 0x54BA: shown.y = Double(e.whole(d))
                    case 0x54CC, 0x54DD: crop.x += e.whole(d)
                    case 0x54AA, 0x54BB: crop.y += e.whole(d)
                    default: break
                    }
                }
            case 0xE1:
                e.forEach(d) { e in
                    switch e.name { case 0xB5: rate = e.real(d); case 0x9F: track.channels = e.whole(d); case 0x6264: bits = e.whole(d); default: break }
                }
            case 0x6D80:
                e.forEach(d) { e in
                    // Sizes and places are those of the file, so what is packed once more can't be found.
                    if e.name == 0x6240 { isUsable = false }
                }
            default: break
            }
        }
        track.kind = switch kind { case 1: .picture; case 2: .sound; case 17: .text; default: .other }
        track.shownSize = shown.x > 0 && shown.y > 0 ? shown : SIMD2(Double(track.size.x &- crop.x), Double(track.size.y &- crop.y))
        track.bits = bits; track.rate = 1...1e6 ~= rate ? Int(rate) : 0
        if track.kind == .sound, track.channels == 0 { track.channels = 1 }
        track.codec = switch name {
        case "V_VP8": "vp08"
        case "V_VP9": "vp09"
        case "V_AV1": "av01"
        case "V_MPEG4/ISO/AVC": "avc1"
        case "V_MPEGH/ISO/HEVC": "hvc1"
        case "A_OPUS": "Opus"
        case "A_VORBIS": "vorb"
        case "A_FLAC": "fLaC"
        case "A_ALAC": "alac"
        case "A_MPEG/L3", "A_MPEG/L2", "A_MPEG/L1": ".mp3"
        case "A_PCM/INT/LIT": switch bits { case 16: "sowt"; case 24: "in24"; case 32: "in32"; default: "none" }
        case "A_PCM/FLOAT/IEEE": bits == 64 ? "fl64" : "fl32"
        case "S_TEXT/UTF8", "S_TEXT/WEBVTT": "utf8"
        case let n: n.utf8.starts(with: "A_AAC".utf8) ? "mp4a" : "none"
        }
        // Numbers with the lowest byte first are said so in this way.
        if name.utf8.starts(with: "A_PCM".utf8), bits > 16 { track.configuration = [1] }
        if !isUsable { track.codec = "none" }
    }
}

extension Movie {
    static func isMatroska(_ d: borrowing Span<UInt8>) -> Bool { d.count > 40 && d[0] == 0x1A && d[1] == 0x45 && d[2] == 0xDF && d[3] == 0xA3 }

    init(matroska d: RawSpan) throws(MediaError) {
        var i = 0
        _ = Element.next(d, &i, d.byteCount)
        var segment = Element.next(d, &i, d.byteCount)
        while let s = segment, s.name != 0x18538067 { segment = Element.next(d, &i, d.byteCount) }
        guard let segment else { throw .damaged }
        // How many nanoseconds a unit of time is.
        var unit = 1_000_000, lines: [Line] = []
        i = segment.start
        while let e = Element.next(d, &i, segment.end) {
            switch e.name {
            case 0x1549A966: e.forEach(d) { e in if e.name == 0x2AD7B1 { unit = max(e.whole(d), 1) } else if e.name == 0x7BA9 { titles.append(("©nam", e.text(d))) } }
            case 0x1654AE6B: e.forEach(d) { e in if e.name == 0xAE { lines.append(Line(d, e)); lines[lines.count - 1].prepare(unit) } }
            case 0x1F43B675: Self.read(d, e, &i, segment.end, unit, &lines)
            case 0x1254C367: e.forEach(d) { e in if e.name == 0x7373 { e.forEach(d) { e in if e.name == 0x67C8 { tag(d, e) } } } }
            case 0x1941A469: e.forEach(d) { e in if e.name == 0x61A7 { attachment(d, e) } }
            default: if e.isOpen { i = segment.end }
            }
        }
        for k in lines.indices { lines[k].finish() }
        tracks = lines.map { $0.track }
        if tracks.isEmpty { throw .damaged }
    }
    private mutating func tag(_ d: RawSpan, _ e: Element) {
        var name = "", text = ""
        e.forEach(d) { e in if e.name == 0x45A3 { name = e.text(d) } else if e.name == 0x4487 { text = e.text(d) } }
        let known: FourLetters? = switch name { case "ARTIST": "©ART"; case "ALBUM": "©alb"; case "GENRE": "©gen"; case "COMMENT": "©cmt"; case "DATE_RELEASED": "©day"; default: nil }
        if let known, !text.isEmpty { titles.append((known, text)) }
    }
    private mutating func attachment(_ d: RawSpan, _ e: Element) {
        var kind = "", data = 0..<0
        e.forEach(d) { e in if e.name == 0x4660 { kind = e.text(d) } else if e.name == 0x465C { data = e.start..<e.end } }
        if cover == nil, kind == "image/jpeg" || kind == "image/png" { cover = d.array(data) }
    }

    /// Reads where the samples are of some seconds of the film.
    private static func read(_ d: RawSpan, _ cluster: Element, _ next: inout Int, _ end: Int, _ unit: Int, _ lines: inout [Line]) {
        var i = cluster.start, time = 0
        while true {
            let before = i
            guard let e = Element.next(d, &i, cluster.end) else { break }
            // Without a length, it ends where something begins that can't be in it.
            if cluster.isOpen, [0x1F43B675, 0x1C53BB6B, 0x1254C367, 0x1549A966, 0x1654AE6B, 0x114D9B74, 0x1941A469, 0x1043A770].contains(e.name) { next = before; return }
            switch e.name {
            case 0xE7: time = e.whole(d)
            case 0xA3: block(d, e, time, unit, &lines, isKey: nil, length: nil, cut: 0)
            case 0xA0:
                var b: Element?, length: Int?, isKey = true, cut = 0
                e.forEach(d) { e in switch e.name { case 0xA1: b = e; case 0x9B: length = e.whole(d); case 0xFB: isKey = false; case 0x75A2: cut = e.signed(d); default: break } }
                if let b { block(d, b, time, unit, &lines, isKey: isKey, length: length, cut: cut) }
            default: break
            }
        }
        if cluster.isOpen { next = end }
    }
    /// One or more samples of a track.
    private static func block(_ d: RawSpan, _ e: Element, _ start: Int, _ unit: Int, _ lines: inout [Line], isKey: Bool?, length: Int?, cut: Int) {
        var i = e.start
        guard let number = Element.number(d, &i, e.end), let k = lines.firstIndex(where: { $0.track.number == number }), i + 3 <= e.end else { return }
        var f = Fields(d, at: i)
        let time = start &+ f.signed(2), flags = f.take(1)
        var sizes: [Int] = []
        if flags & 6 != 0 {
            let n = f.take(1) + 1
            i = f.position
            switch flags >> 1 & 3 {
            case 1: for _ in 1..<max(n, 1) where sizes.count < n - 1 { var s = 0, b = 255; while b == 255, i < e.end { b = Int(d.load(fromByteOffset: i, as: UInt8.self)); s += b; i += 1 }; sizes.append(s) }
            case 2: sizes = [Int](repeating: (e.end - i) / n, count: n - 1)
            default:
                for m in 0..<n - 1 {
                    let at = i
                    guard let v = Element.number(d, &i, e.end) else { return }
                    // The first is a size, and each after it how much more or less that is than the one before.
                    let s = m == 0 ? v : sizes[m - 1] + v - (1 << (7 * (i - at) - 1) - 1)
                    guard 0...e.end ~= s else { return }
                    sizes.append(s)
                }
            }
            f.position = i
        }
        let last = e.end - f.position - sizes.reduce(0, +)
        guard last >= 0 else { return }
        sizes.append(last)
        lines[k].cut = cut
        let each = length.map { $0 / sizes.count }
        for (m, s) in sizes.enumerated() {
            let shown = lines[k].time(time, unit, plus: m, each: each)
            lines[k].track.samples.append(MovieSample(offset: f.position, size: s, time: shown, shown: shown, duration: each.map { lines[k].units($0, unit) } ?? 0, isKey: isKey ?? (flags & 0x80 != 0)))
            f.position += s
        }
    }
}

extension Line {
    /// Units of sound are those of its samples, so that nothing is lost.
    mutating func prepare(_ unit: Int) { track.scale = track.kind == .sound && track.rate > 0 ? track.codec == "Opus" ? 48000 : track.rate : max(1_000_000_000 / unit, 1) }
    func units(_ t: Int, _ unit: Int) -> Int { track.kind != .sound ? t : own(Double(t) * Double(unit)) }
    /// Nanoseconds in units of the track. What is damaged can say anything.
    private func own(_ n: Double) -> Int { let t = (n * Double(track.scale) / 1e9).rounded(); return abs(t) < 1e15 ? Int(t) : 0 }
    func time(_ t: Int, _ unit: Int, plus m: Int, each: Int?) -> Int {
        let more = each.map { units($0, unit) } ?? own(Double(nanoseconds))
        return units(t, unit) &+ m &* more
    }
    /// What only is known once all samples are there.
    mutating func finish() {
        let each = own(Double(nanoseconds)), n = track.samples.count
        guard n > 0 else { return }
        // A picture is there until the next one is, whatever order they come in.
        let times = track.samples.map { $0.shown }.sorted()
        for i in track.samples.indices where track.samples[i].duration == 0 {
            let t = track.samples[i].shown
            var a = 0, b = n
            while a < b { let m = (a + b) / 2; if times[m] <= t { a = m + 1 } else { b = m } }
            track.samples[i].duration = a < n ? times[a] - t : max(each, n > 1 ? (times[n - 1] - times[0]) / (n - 1) : 0)
        }
        if track.kind == .sound {
            track.start = own(Double(delay))
            if cut > 0 { track.cut = own(Double(cut)) }
        }
    }
}
