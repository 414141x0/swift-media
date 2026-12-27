// Sound/Opus.swift
// Opus, RFC 6716 with the changes of RFC 8251: speech below, music above, or both at once.

import MediaBits

/// What a file says about its Opus streams.
struct OpusSettings: Sendable {
    var channels = 0
    /// How many samples come first that aren't to be heard.
    var skip = 0
    var gain: Float = 1
    /// How many streams there are, how many of these have two channels, and which channel of them each channel of the file is.
    var streams = 1, pairs = 0, map: [Int] = []

    /// - Parameter isBox: As MP4 has it, with the highest byte first and without a name.
    init(_ d: RawSpan, isBox: Bool) throws(MediaError) {
        let at = isBox ? 0 : 8
        guard d.byteCount >= at + 11 else { throw .short }
        func byte(_ i: Int) -> Int { Int(d.load(fromByteOffset: at + i, as: UInt8.self)) }
        func two(_ i: Int) -> Int { isBox ? byte(i) << 8 | byte(i + 1) : byte(i + 1) << 8 | byte(i) }
        guard byte(0) < 16 else { throw .unsupported }
        channels = byte(1); skip = two(2)
        let g = Int(Int16(truncatingIfNeeded: two(8)))
        if g != 0 { gain = Float(exponential(Double(g) / 256 * 0.11512925464970229)) }
        let family = byte(10)
        guard channels > 0 else { throw .damaged }
        if family == 0 {
            guard channels <= 2 else { throw .damaged }
            pairs = channels - 1; map = Array(0..<channels)
            return
        }
        // Ambisonics with a matrix of their own would need more than a map.
        guard family != 3 else { throw .unsupported }
        guard d.byteCount >= at + 13 + channels else { throw .short }
        streams = byte(11); pairs = byte(12)
        guard streams > 0, pairs <= streams, streams + pairs <= 255 else { throw .damaged }
        let places = playerPlaces(channels)
        map = [Int](repeating: 255, count: channels)
        for c in 0..<channels { let m = byte(13 + c); guard m == 255 || m < streams + pairs else { throw .damaged }; map[family == 1 ? places[c] : c] = m }
    }
}

/// One packet: what kind it is of, and its frames.
private struct OpusPacket {
    /// Speech, both, or music.
    enum Kind { case speech, both, music }
    let kind: Kind
    /// How many samples a frame has, at 48 kHz.
    let size: Int
    let isPair: Bool
    /// Speech at so many kHz, and music up to that band.
    let rate: Int, bands: Int
    private(set) var frames: [Range<Int>] = []
    /// Where the next stream begins, if this one says how long it is.
    private(set) var end = 0

    init?(_ d: RawSpan, at start: Int, saysLength: Bool) {
        func byte(_ i: Int) -> Int { Int(d.load(fromByteOffset: i, as: UInt8.self)) }
        guard start < d.byteCount else { return nil }
        let t = byte(start), config = t >> 3
        kind = config < 12 ? .speech : config < 16 ? .both : .music
        size = kind == .speech ? [480, 960, 1920, 2880][config & 3] : kind == .both ? 480 << (config & 1) : 120 << (config & 3)
        isPair = t & 4 != 0
        rate = kind == .speech ? 8 + 4 * (config >> 2) : 16
        bands = kind == .speech ? config < 4 ? 13 : 17 : kind == .both ? config < 14 ? 19 : 21 : [13, 17, 19, 21][config >> 2 & 3]
        var at = start + 1, end = d.byteCount, isEven = true, count = 1, sizes: [Int] = []
        func readSize() -> Int? {
            guard at < end else { return nil }
            let a = byte(at)
            at += 1
            if a < 252 { return a }
            guard at < end else { return nil }
            at += 1
            return a + 4 * byte(at - 1)
        }
        switch t & 3 {
        case 0: break
        case 1: count = 2
        case 2: count = 2; isEven = false; guard let s = readSize() else { return nil }; sizes = [s]
        default:
            guard at < end else { return nil }
            let f = byte(at)
            at += 1; count = f & 63; isEven = f & 128 == 0
            guard count > 0, count * size <= 5760 else { return nil }
            if f & 64 != 0 { var p = 255; while p == 255 { guard at < end else { return nil }; p = byte(at); at += 1; end -= min(p, 254) } }
            if !isEven { for _ in 1..<count { guard let s = readSize() else { return nil }; sizes.append(s) } }
        }
        let known = sizes.reduce(0, +)
        if saysLength { guard let s = readSize() else { return nil }; if isEven { sizes = Array(repeating: s, count: count) } else { sizes.append(s) } }
        else if isEven { guard end >= at, (end - at) % count == 0 else { return nil }; sizes = Array(repeating: (end - at) / count, count: count) }
        else { sizes.append(end - at - known) }
        for s in sizes { guard s >= 0, at + s <= end else { return nil }; frames.append(at..<at + s); at += s }
        // What fills the packet up comes behind.
        self.end = at + (d.byteCount - end)
    }
    /// How many samples a packet has for each channel, or 0 if it is damaged.
    static func length(_ d: RawSpan) -> Int { OpusPacket(d, at: 0, saysLength: false).map { $0.frames.count * $0.size } ?? 0 }
}
/// How many samples a packet has for each channel. All streams of it have the same.
func opusLength(_ d: RawSpan, _ s: OpusSettings) -> Int { OpusPacket(d, at: 0, saysLength: s.streams > 1).map { $0.frames.count * $0.size } ?? 0 }

/// One stream of one or two channels.
private struct OpusStream: ~Copyable {
    let channels: Int
    private var speech = SpeechDecoder(), music: MusicDecoder
    private var last: OpusPacket.Kind?, wasHelped = false
    /// The samples of a frame, and of 5 ms around a change, those of the second channel `far` from the first.
    private(set) var now = [Float](repeating: 0, count: 2 * Self.far)
    private var change = [Float](repeating: 0, count: 480)
    /// The last samples that were heard, to go on with if there is nothing else, and for how many this was so.
    private var heard = [Float](repeating: 0, count: 2 * Self.room), here = 1440, missing = 0
    private static let room = 16 * 1440
    static let far = 2880
    private static let window: [Float] = (0..<120).map { let s = sineAndCosine(.pi / 2 * (Double($0) + 0.5) / 120).sine, w = sineAndCosine(.pi / 2 * s * s).sine; return Float(w * w) }

    init(channels: Int) { self.channels = channels; music = MusicDecoder(channels: channels) }

    /// Decodes a frame into `now`.
    mutating func decode(_ d: RawSpan, _ p: OpusPacket) {
        let n = p.size
        defer { remember(n) }
        guard d.byteCount > 1 else {
            // Nothing was sent, because nothing was said.
            Self.goOn(heard, here, &missing, &now, channels, n, Self.far)
            wasHelped = false
            return
        }
        missing = 0
        var b = RangeBits(d), hasChange = last != nil && (p.kind == .music ? last != .music && !wasHelped : last == .music)
        if p.kind != .music { for i in now.indices { now[i] = 0 } }
        if p.kind != .music {
            if last == .music { speech.reset() }
            var out = now.mutableSpan, made = 0
            while made < n {
                made += speech.decode(&b, isNew: made == 0, coded: p.isPair ? 2 : 1, rate: p.rate, length: n / 48, into: &out, made, Self.far, channels)
            }
        }
        // At a change between speech and music 5 ms can be there as music as well.
        var help = 0, isBefore = false
        if p.kind != .music, b.used + 17 + (p.kind == .both ? 20 : 0) <= 8 * d.byteCount, p.kind == .speech || b.flag(12) {
            isBefore = b.flag(1)
            help = p.kind == .both ? b.number(below: 256) + 2 : d.byteCount - (b.used + 7) / 8
            if (d.byteCount - help) * 8 < b.used { help = 0 } else { b.drop(help) }
        }
        if help > 0 { hasChange = false }
        if hasChange { Self.goOn(heard, here, &missing, &change, channels, 240, 240) }
        let coded = p.isPair ? 2 : 1
        func readHelp(_ music: inout MusicDecoder, _ change: inout [Float]) {
            var c = change.mutableSpan, h = RangeBits(d.extracting((d.byteCount - help)...))
            music.decode(&h, bands: 0..<p.bands, coded: coded, scale: 1, into: &c, 0, 240)
        }
        if help > 0, isBefore { readHelp(&music, &change) }
        if p.kind != .speech {
            if let last, last != p.kind, !wasHelped { music.reset() }
            if b.end > 1 {
                var x = now.mutableSpan
                if p.kind == .music { music.decode(&b, bands: 0..<p.bands, coded: coded, scale: n.trailingZeroBitCount - 3, into: &x, 0, Self.far) } else {
                    var out = [Float](repeating: 0, count: 2 * 960)
                    var o = out.mutableSpan
                    music.decode(&b, bands: 17..<p.bands, coded: coded, scale: n.trailingZeroBitCount - 3, into: &o, 0, 960)
                    for c in 0..<channels { for i in 0..<n { x[c * Self.far + i] += o[c * 960 + i] } }
                }
            } else if p.kind == .music { for i in now.indices { now[i] = 0 } }
        } else if last == .both, !(help > 0 && isBefore && wasHelped) {
            // The music of the last frame fades out.
            let quiet: [UInt8] = [255, 255]
            var q = RangeBits(quiet.span.bytes), c = [Float](repeating: 0, count: 240)
            var o = c.mutableSpan
            music.decode(&q, bands: 0..<p.bands, coded: coded, scale: 0, into: &o, 0, 120)
            for k in 0..<channels { for i in 0..<120 { now[k * Self.far + i] += c[k * 120 + i] } }
        }
        if help > 0, !isBefore {
            music.reset()
            readHelp(&music, &change)
            for c in 0..<channels { for i in 0..<120 { let k = c * Self.far + n - 120 + i, w = Self.window[i]; now[k] += w * (change[c * 240 + 120 + i] - now[k]) } }
        } else if help > 0 || hasChange {
            for c in 0..<channels {
                let k = c * Self.far, isShort = n < 240
                if !isShort { for i in 0..<120 { now[k + i] = change[c * 240 + i] } }
                for i in 0..<120 { let j = k + (isShort ? 0 : 120) + i, v = change[c * 240 + (isShort ? 0 : 120) + i]; now[j] = v + Self.window[i] * (now[j] - v) }
            }
        }
        last = p.kind; wasHelped = help > 0 && !isBefore
    }

    private mutating func remember(_ n: Int) {
        var h = heard.mutableSpan
        if here + n > Self.room { for c in 0..<channels { for i in 0..<1440 { h[c * Self.room + i] = h[c * Self.room + here - 1440 + i] } }; here = 1440 }
        let x = now.span
        for c in 0..<channels { for i in 0..<n { h[c * Self.room + here + i] = x[c * Self.far + i] } }
        here += n
    }
    /// Goes on with the wave that was heard last, more quietly each time.
    private static func goOn(_ heard: [Float], _ here: Int, _ missing: inout Int, _ out: inout [Float], _ channels: Int, _ n: Int, _ far: Int) {
        var best = 480, most: Float = 0
        for lag in 96...720 {
            var both: Float = 0, own: Float = 1e-9
            for i in stride(from: here - 720, to: here, by: 3) { both += heard[i] * heard[i - lag]; own += heard[i - lag] * heard[i - lag] }
            if both > 0, both * both / own > most { most = both * both / own; best = lag }
        }
        for c in 0..<channels {
            for i in 0..<n { out[c * far + i] = heard[c * room + here - best + i % best] * max(0, 1 - Float(missing + i) / 2880) }
        }
        missing += n
    }
}

/// All streams of a file.
struct OpusDecoder: ~Copyable {
    private let settings: OpusSettings
    private var streams: [Boxed<OpusStream>]

    init(_ s: OpusSettings) { settings = s; streams = (0..<s.streams).map { Boxed(OpusStream(channels: $0 < s.pairs ? 2 : 1)) } }

    /// Decodes a packet. Returns false if it is damaged.
    mutating func decode(_ d: RawSpan, count: Int, into out: inout MutableSpan<Float>, at start: Int) -> Bool {
        var at = 0
        for (k, stream) in streams.enumerated() {
            guard let p = OpusPacket(d, at: at, saysLength: k + 1 < streams.count) else { return false }
            at = p.end
            var made = 0
            for f in p.frames {
                stream.value.decode(d.extracting(f), p)
                for (c, m) in settings.map.enumerated() where m < 255 {
                    let own = m < 2 * settings.pairs ? m / 2 : m - settings.pairs, half = m < 2 * settings.pairs ? m & 1 : 0
                    if own != k { continue }
                    let now = stream.value.now, x = now.span, from = half * OpusStream.far
                    for i in 0..<max(min(p.size, count - made), 0) { out[start &+ c &+ (made &+ i) &* settings.channels] = x[from &+ i] * settings.gain }
                }
                made += p.size
            }
        }
        return true
    }
}
