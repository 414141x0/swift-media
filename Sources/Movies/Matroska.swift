// Movies/Matroska.swift
// Matroska files, of which WebM is a kind: elements with a number for a name, in elements.

internal import MediaBits

/// Something with a number for a name, and where its contents are.
struct Element: Sendable {
    var name: UInt32, start: Int, end: Int
    /// Whether its length isn't known, as in films that are sent while they are made.
    var isOpen = false
    /// Where its name is.
    var head = 0

    /// The one at `i`, which goes on behind it. Nothing at the end, or if it isn't one.
    static func next(_ d: RawSpan, _ i: inout Int, _ end: Int) -> Element? {
        guard i < min(end, d.byteCount) else { return nil }
        let first = d.load(fromByteOffset: i, as: UInt8.self), n = first.leadingZeroBitCount + 1, head = i
        guard n <= 4, i + n < min(end, d.byteCount) else { return nil }
        var name: UInt32 = 0
        for k in 0..<n { name = name << 8 | UInt32(d.load(fromByteOffset: i + k, as: UInt8.self)) }
        i += n
        guard let size = number(d, &i, end) else { return nil }
        let start = i
        if size < 0 { i = end; return Element(name: name, start: start, end: end, isOpen: true, head: head) }
        i = size > end - start ? end : start + size
        return Element(name: name, start: start, end: i, head: head)
    }
    /// The one at `i` of a file, of which no more is read than its name and length.
    static func next(_ w: inout MediaWindow, _ i: inout Int, _ end: Int) -> Element? {
        guard i < end else { return nil }
        let (bytes, r) = w.take(i..<i + 12), place = i - r.lowerBound
        var k = r.lowerBound
        guard var e = next(bytes.span.bytes, &k, end - place) else { return nil }
        e.start += place; e.end += place; e.head += place; i = place + k
        return e
    }
    /// All of it, as a part of the file, and what is there.
    func load(_ w: inout MediaWindow) -> (bytes: [UInt8], element: Element) {
        let (bytes, r) = w.take(start..<end)
        var e = self
        e.start = r.lowerBound; e.end = r.upperBound
        return (bytes, e)
    }
    func forEach(_ w: inout MediaWindow, _ body: (Element, inout MediaWindow) -> Void) { var i = start; while let e = Element.next(&w, &i, end) { body(e, &w) } }
    /// A number that says itself how long it is, or -1 if all of its bits are set.
    static func number(_ d: RawSpan, _ i: inout Int, _ end: Int) -> Int? {
        guard i < min(end, d.byteCount) else { return nil }
        let first = d.load(fromByteOffset: i, as: UInt8.self), n = first.leadingZeroBitCount + 1
        guard n <= 8, i + n <= min(end, d.byteCount) else { return nil }
        var v = Int(first) & (0xFF >> n)
        for k in 1..<max(n, 1) where k < n { v = v << 8 | Int(d.load(fromByteOffset: i + k, as: UInt8.self)) }
        i += n
        return v == 1 << (7 * n) - 1 ? -1 : v
    }
    func forEach(_ d: RawSpan, _ body: (Element) -> Void) { var i = start; while let e = Element.next(d, &i, end) { body(e) } }

    // What it holds.
    func whole(_ d: RawSpan) -> Int { var f = Fields(d, at: start); return f.take(min(end - start, 8)) }
    func whole(_ w: inout MediaWindow) -> Int { var e = self; e.end = min(end, start + 8); let (bytes, all) = e.load(&w); return all.whole(bytes.span.bytes) }
    func signed(_ d: RawSpan) -> Int { var f = Fields(d, at: start); let n = min(end - start, 8); return n == 0 ? 0 : f.signed(n) }
    func real(_ d: RawSpan) -> Double {
        let v = whole(d), r = end - start == 4 ? Double(Float(bitPattern: UInt32(truncatingIfNeeded: v))) : end - start == 8 ? Double(bitPattern: UInt64(bitPattern: Int64(v))) : 0
        return r.isFinite ? r : 0
    }
    func text(_ d: RawSpan) -> String { String(decoding: d.array(start..<end).prefix { $0 != 0 }, as: UTF8.self) }
}

/// What is said about a track before its samples come.
struct Line: Sendable {
    var track = MovieTrack(), name = "", nanoseconds = 0, delay = 0, isUsable = true
    /// How many nanoseconds at the end of the last sample aren't to be heard, and when the first one begins, once that is known.
    var cut = 0, zero = 0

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

    init(matroska source: MediaSource, _ search: Search) throws(MediaError) {
        // To look for samples from one end to the other is faster in large pieces, whatever is between them.
        var w = MediaWindow(source, size: search == .now ? 1 << 20 : 1 << 14), i = 0
        let size = source.count
        _ = Element.next(&w, &i, size)
        var segment = Element.next(&w, &i, size)
        while let s = segment, s.name != 0x18538067 { segment = Element.next(&w, &i, size) }
        guard let segment else { throw .damaged }
        var head = Head(), lines: [Line] = [], isLater = search == .later
        i = segment.start
        while let e = Element.next(&w, &i, segment.end) {
            switch e.name {
            case 0x1F43B675:
                if isLater {
                    isLater = false
                    let known = titles
                    // What is behind all samples is where the file says that it is.
                    for k in head.places.indices where segment.start + head.places[k].place >= e.end {
                        var i = segment.start + head.places[k].place
                        if let e = Element.next(&w, &i, segment.end), e.name == head.places[k].name { read(&w, e, &head, &lines) }
                    }
                    if head.duration > 0, !head.cues.isEmpty, !lines.isEmpty { tracks = LaterSamples.tracks(lines, head, e, segment, source); return }
                    // There is no index, so that all of it is looked through.
                    titles = known; w = MediaWindow(source, size: 1 << 20)
                }
                var walk = MatroskaWalk(w, lines, head.unit, e, segment.end)
                lines = []; w = MediaWindow(MediaSource([]))
                while walk.isInside, walk.step() {}
                lines = walk.lines; w = walk.window; i = walk.i
            default:
                read(&w, e, &head, &lines)
                if e.isOpen { i = segment.end }
            }
        }
        for k in lines.indices { lines[k].finish() }
        tracks = lines.map { $0.track }
        if tracks.isEmpty { throw .damaged }
    }

    /// What is said about the whole film.
    struct Head {
        /// How many nanoseconds a unit of time is.
        var unit = 1_000_000
        /// In these units.
        var duration = 0.0
        /// Where in the segment other parts are.
        var places: [(name: UInt32, place: Int)] = []
        var cues: [LaterSamples.Cue] = []
    }
    /// Reads a part that is no sample.
    private mutating func read(_ w: inout MediaWindow, _ e: Element, _ head: inout Head, _ lines: inout [Line]) {
        guard [0x1549A966, 0x1654AE6B, 0x1254C367, 0x1941A469, 0x114D9B74, 0x1C53BB6B].contains(e.name) else { return }
        let (bytes, all) = e.load(&w), d = bytes.span.bytes
        all.forEach(d) { e in
            switch e.name {
            case 0x2AD7B1: head.unit = max(e.whole(d), 1)
            case 0x4489: head.duration = e.real(d)
            case 0x7BA9: titles.append(("©nam", e.text(d)))
            case 0xAE: lines.append(Line(d, e)); lines[lines.count - 1].prepare(head.unit)
            case 0x7373: e.forEach(d) { e in if e.name == 0x67C8 { tag(d, e) } }
            case 0x61A7: attachment(d, e)
            case 0x4DBB:
                var name = 0, place = -1
                e.forEach(d) { e in if e.name == 0x53AB { name = e.whole(d) } else if e.name == 0x53AC { place = e.whole(d) } }
                if place >= 0, place < w.source.count { head.places.append((UInt32(truncatingIfNeeded: name), place)) }
            case 0xBB:
                var time = 0
                e.forEach(d) { e in
                    if e.name == 0xB3 { time = e.whole(d) }
                    if e.name == 0xB7 {
                        var c = LaterSamples.Cue(time: time, place: -1, track: 0, inside: nil)
                        e.forEach(d) { e in switch e.name { case 0xF7: c.track = e.whole(d); case 0xF1: c.place = e.whole(d); case 0xF0: c.inside = e.whole(d); default: break } }
                        if c.place >= 0, c.place < w.source.count { head.cues.append(c) }
                    }
                }
            default: break
            }
        }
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

}

/// Goes through a file from one sample to the next.
struct MatroskaWalk: Sendable {
    private(set) var window: MediaWindow
    /// The tracks whose samples are wanted.
    private(set) var lines: [Line]
    private let unit: Int, end: Int, first: Int
    /// The next element, those that it is in, and the time that counts there.
    private(set) var i: Int
    private var cluster: Element?, time = 0, hasTime = false
    var isInside: Bool { cluster != nil }

    /// Begins inside of one.
    init(_ window: MediaWindow, _ lines: [Line], _ unit: Int, _ cluster: Element, _ end: Int) {
        self.window = window; self.lines = lines; self.unit = unit; self.cluster = cluster; self.end = end; first = cluster.start; i = first
    }
    /// Begins with the first sample of a track.
    init(_ s: LaterSamples, _ source: MediaSource) { window = MediaWindow(source, size: 1 << 16); lines = [s.line]; unit = s.unit; end = s.end; first = s.first; i = s.first }

    /// Goes on by one element. Returns false at the end.
    mutating func step() -> Bool {
        guard let c = cluster else {
            guard let e = Element.next(&window, &i, end) else { return false }
            if e.name == 0x1F43B675 { cluster = e; i = e.start; time = 0; hasTime = false } else if e.isOpen { return false }
            return true
        }
        let before = i
        guard let e = Element.next(&window, &i, c.end) else { cluster = nil; i = c.isOpen ? end : c.end; return i < end }
        // Without a length, it ends where something begins that can't be in it.
        if c.isOpen, [0x1F43B675, 0x1C53BB6B, 0x1254C367, 0x1549A966, 0x1654AE6B, 0x114D9B74, 0x1941A469, 0x1043A770].contains(e.name) { i = before; cluster = nil; return true }
        switch e.name {
        case 0xE7: time = e.whole(&window); hasTime = true
        case 0xA3: block(e, isKey: nil, length: nil, cut: 0)
        case 0xA0:
            var b: Element?, length: Int?, isKey = true, cut = 0
            e.forEach(&window) { e, w in switch e.name { case 0xA1: b = e; case 0x9B: length = e.whole(&w); case 0xFB: isKey = false; case 0x75A2: let (bytes, e) = e.load(&w); cut = e.signed(bytes.span.bytes); default: break } }
            if let b { block(b, isKey: isKey, length: length, cut: cut) }
        default: break
        }
        return true
    }
    /// The next samples, one or more, or none at the end.
    mutating func next() -> [MovieSample] {
        while lines[0].track.samples.isEmpty, step() {}
        defer { lines[0].track.samples.removeAll(keepingCapacity: true) }
        return lines[0].track.samples
    }
    /// Goes to where some seconds of the film begin, or to its first ones if there is nothing such.
    mutating func seek(_ place: Int) {
        lines[0].track.samples = []; cluster = nil; i = place
        if !step() || cluster == nil { cluster = nil; i = first }
    }
    /// The samples of one place.
    mutating func samples(_ c: LaterSamples.Cue) -> [MovieSample] {
        seek(c.place)
        guard let e = cluster else { return [] }
        if let inside = c.inside, e.start + inside < e.end {
            // Where the samples are is known, but not when before the time of all was read.
            while isInside, !hasTime, step() {}
            if isInside { lines[0].track.samples = []; i = e.start + inside; if step(), !lines[0].track.samples.isEmpty { return next() } }
        }
        seek(c.place)
        while isInside, lines[0].track.samples.isEmpty || lines[0].track.samples.last!.shown < c.time, step() {}
        return next().filter { $0.shown == c.time }
    }
    /// One or more samples of a track.
    private mutating func block(_ whole: Element, isKey: Bool?, length: Int?, cut: Int) {
        // No more of it than what comes before the samples.
        var (bytes, r) = window.take(whole.start..<min(whole.start + 16, whole.end))
        guard let first = bytes[r].first else { return }
        let flagsAt = r.lowerBound + first.leadingZeroBitCount + 3
        // The sizes of several samples in one can take more.
        if flagsAt < r.upperBound, bytes[flagsAt] & 6 != 0 { (bytes, r) = window.take(whole.start..<min(whole.start + 4096, whole.end)) }
        let d = bytes.span.bytes, place = whole.start - r.lowerBound
        var i = r.lowerBound, e = whole
        e.start -= place; e.end -= place
        guard let number = Element.number(d, &i, e.end), let k = lines.firstIndex(where: { $0.track.number == number }), i + 3 <= e.end else { return }
        var f = Fields(d, at: i)
        let time = self.time &+ f.signed(2), flags = f.take(1)
        var sizes: [Int] = []
        if flags & 6 != 0 {
            let n = f.take(1) + 1
            i = f.position
            switch flags >> 1 & 3 {
            case 1: for _ in 1..<max(n, 1) where sizes.count < n - 1 { var s = 0, b = 255; while b == 255, i < min(e.end, d.byteCount) { b = Int(d.load(fromByteOffset: i, as: UInt8.self)); s += b; i += 1 }; sizes.append(s) }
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
            lines[k].track.samples.append(MovieSample(offset: place + f.position, size: s, time: shown, shown: shown, duration: each.map { lines[k].units($0, unit) } ?? 0, isKey: isKey ?? (flags & 0x80 != 0)))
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
        return units(t, unit) &+ m &* more &- zero
    }
    /// Sound counts its time from its first sample, which can come later than the first picture.
    mutating func begin(_ time: Int) {
        guard time != 0 else { return }
        zero = time; track.delay = Double(time) / Double(max(track.scale, 1))
        for i in track.samples.indices { track.samples[i].time -= time; track.samples[i].shown -= time }
    }
    /// What only is known once all samples are there.
    mutating func finish() {
        let each = own(Double(nanoseconds)), n = track.samples.count
        if track.kind == .sound { track.start = own(Double(delay)) }
        guard n > 0 else { return }
        if track.kind == .sound { begin(track.samples[0].shown) }
        // A picture is there until the next one is, whatever order they come in.
        let times = track.samples.map { $0.shown }.sorted()
        for i in track.samples.indices where track.samples[i].duration == 0 {
            let t = track.samples[i].shown
            var a = 0, b = n
            while a < b { let m = (a + b) / 2; if times[m] <= t { a = m + 1 } else { b = m } }
            track.samples[i].duration = a < n ? times[a] - t : max(each, n > 1 ? (times[n - 1] - times[0]) / (n - 1) : 0)
        }
        if track.kind == .sound {
            if cut > 0 { track.cut = own(Double(cut)) }
        }
    }
}

/// What there is to find the samples of a track in a file that isn't looked through.
final class LaterSamples: Sendable {
    /// Where some seconds of the film begin, and where in them a sample of a track is.
    struct Cue: Sendable { var time: Int, place: Int, track: Int, inside: Int? }
    let line: Line, unit: Int, first: Int, end: Int, duration: Double
    /// In the order of time, which is that of the track. `own` says whether they are samples of this very track.
    private let cues: [Cue], isOwn: Bool

    /// - Parameter first: What the first samples are in.
    static func tracks(_ lines: [Line], _ head: Movie.Head, _ first: Element, _ segment: Element, _ source: MediaSource) -> [MovieTrack] {
        // Sound can begin later than the film. That is seen in the first seconds.
        var walk = MatroskaWalk(MediaWindow(source, size: 1 << 16), lines, head.unit, first, segment.end), n = 0
        while n < 4096, walk.lines.contains(where: { $0.track.kind == .sound && $0.track.samples.isEmpty }), walk.step() { n += 1 }
        return lines.indices.map { k in
            var line = lines[k]
            if line.track.kind == .sound, let s = walk.lines[k].track.samples.first { line.begin(s.shown) }
            line.finish()
            var track = line.track
            track.later = LaterSamples(line, head, first.head, segment)
            return track
        }
    }
    private init(_ line: Line, _ head: Movie.Head, _ first: Int, _ segment: Element) {
        self.line = line; self.first = first; unit = head.unit; end = segment.end
        duration = max(head.duration * Double(head.unit) / 1e9 - line.track.delay, 0)
        let own = head.cues.filter { $0.track == line.track.number }
        isOwn = !own.isEmpty
        cues = (own.isEmpty ? head.cues : own).map { Cue(time: line.time($0.time, head.unit, plus: 0, each: nil), place: segment.start + $0.place, track: $0.track, inside: $0.inside) }.sorted { $0.time < $1.time }
    }
    var picturesPerSecond: Double { line.nanoseconds > 0 ? 1e9 / Double(line.nanoseconds) : 0 }
    /// Where to begin to find what comes at a time.
    func place(before time: Int) -> Int {
        var a = 0, b = cues.count
        while a < b { let m = (a + b) / 2; if cues[m].time <= time { a = m + 1 } else { b = m } }
        return a > 0 ? cues[a - 1].place : first
    }
    /// The track with all of its samples.
    func all(in source: MediaSource) -> MovieTrack {
        var walk = MatroskaWalk(self, source), whole = line
        // Of texts it is known where each is.
        if line.track.kind == .text, isOwn { for c in cues { whole.track.samples += walk.samples(c) } } else {
            while case let more = walk.next(), !more.isEmpty { whole.track.samples += more }
        }
        whole.cut = walk.lines[0].cut
        whole.finish()
        return whole.track
    }
}
