// Sound/Packed.swift
// Sound that is packed in files for films, or in Apple's own ones.

import MediaBits
import Movies

/// What such a file says about its sound.
struct PackedSound {
    var packets = Packets(size: 0), coding: Coding, format: SoundFormat, rate = 0, channels = 0, skip = 0, count = 0

    /// What a decoder has to know, as it is written for MPEG-4: boxes in boxes, each with a number for its kind.
    private static func aac(_ d: RawSpan) throws(MediaError) -> (kind: Int, settings: AACSettings?) {
        var i = 0, kind = 0x40
        if d.byteCount > 4, d.load(fromByteOffset: 0, as: UInt32.self) == 0 { i = 4 }
        while i + 2 <= d.byteCount {
            let tag = d.load(fromByteOffset: i, as: UInt8.self)
            var n = 0
            repeat { i += 1; if i >= d.byteCount { throw .short }; n = n << 7 | Int(d.load(fromByteOffset: i, as: UInt8.self) & 127) } while d.load(fromByteOffset: i, as: UInt8.self) > 127
            i += 1
            switch tag {
            case 3:
                guard i + 3 <= d.byteCount else { throw .short }
                let f = d.load(fromByteOffset: i + 2, as: UInt8.self)
                i += 3 + (f & 128 != 0 ? 2 : 0) + (f & 32 != 0 ? 2 : 0)
                if f & 64 != 0 { throw .unsupported }
            case 4: guard i + 13 <= d.byteCount else { throw .short }; kind = Int(d.load(fromByteOffset: i, as: UInt8.self)); i += 13
            case 5: guard i + n <= d.byteCount else { throw .short }; return (kind, try AACSettings(d.extracting(i..<i + n)))
            default: i += n
            }
        }
        return (kind, nil)
    }

    /// Sound of a film, or of a file that has nothing else.
    init(_ source: MediaSource, _ t: MovieTrack) throws(MediaError) {
        var w = MediaWindow(source, size: 4096)
        rate = t.rate; channels = t.channels; skip = max(t.start, 0)
        guard let first = t.samples.first, t.scale > 0 else { throw .short }
        for s in t.samples where s.offset >= 0 && s.size >= 0 && s.offset <= source.count - s.size { packets.starts.append(s.offset); packets.ends.append(s.offset + s.size); packets.firsts.append(s.time) }
        let end = t.samples.last.map { $0.time + $0.duration } ?? 0
        packets.firsts.append(end)
        packets.size = first.duration
        func isPlain(_ f: PlainFormat) -> Coding {
            // Each sample is a packet of its own, which would be slow.
            var p = Packets(size: 4096), at = 0, i = 0
            let n = f.bytes * channels
            while i < packets.starts.count {
                let a = packets.starts[i]
                var e = packets.ends[i]
                while i + 1 < packets.starts.count, packets.starts[i + 1] == e, e - a < 4096 * n { i += 1; e = packets.ends[i] }
                // Some files say that a sample of one channel is as long as all are.
                let bytes = t.samples[0].size * channels == n || t.samples[0].size == 1 ? (e - a) * (t.samples[0].size == 1 ? n : 1) : e - a
                p.starts.append(a); p.ends.append(min(a + bytes, source.count)); p.firsts.append(at)
                at += bytes / n; p.size = max(p.size, bytes / n)
                i += 1
            }
            p.firsts.append(at)
            packets = p
            return .plain(f)
        }
        switch t.codec {
        case "mp4a":
            // Matroska files have it without boxes around it.
            let isBare = (t.configuration.first ?? 0) & 0xF8 != 0, (kind, settings) = isBare ? (0x40, try AACSettings(t.configuration.span.bytes)) : try Self.aac(t.configuration.span.bytes)
            if kind == 0x69 || kind == 0x6B || settings == nil && t.configuration.isEmpty {
                guard let h = MPEGHeader(&w, at: first.offset) else { throw .unsupported }
                rate = h.rate; channels = h.channels; coding = .mpeg(channels: h.channels); format = .mpeg; packets.size = h.samples; packets.firsts = []
            } else {
                guard let settings else { throw .unsupported }
                rate = settings.rate; channels = settings.channels; coding = .aac(settings); format = .aac; packets.size = 1024; packets.firsts = []
            }
        case "vorb":
            let s = try VorbisSettings(packed: t.configuration.span.bytes)
            rate = s.rate; channels = s.channels; coding = .vorbis([(0, s)]); format = .vorbis
            measure(&w, 0, s, at: 0)
        case "Opus":
            let c = t.configuration.span.bytes, s = try OpusSettings(c, isBox: c.byteCount < 8 || c.load(fromByteOffset: 0, as: UInt32.self, .bigEndian) != 0x4F70_7573)
            rate = 48000; channels = s.channels; coding = .opus([(0, s)]); format = .opus
            packets.size = 0
            measure(0, at: 0) { let (bytes, r) = w.take($0); return opusLength(bytes.span.bytes.extracting(r), s) }
        case "alac": let s = try ALACSettings(t.configuration.span.bytes); rate = s.rate; channels = s.channels; coding = .alac(s); format = .alac; packets.size = s.size
        case "fLaC":
            let s = FLACSettings(Bits(t.configuration.span.bytes, at: 64 + 80))
            rate = s.rate; channels = s.channels; coding = .flac(s); format = .flac; packets.size = t.samples.reduce(0) { max($0, $1.duration) }
        case ".mp3": guard let h = MPEGHeader(&w, at: first.offset) else { throw .unsupported }; rate = h.rate; channels = h.channels; coding = .mpeg(channels: h.channels); format = .mpeg; packets.size = h.samples; packets.firsts = []
        case "sowt": format = .plain; coding = .plain(PlainFormat(kind: .signed, bytes: 2)); coding = isPlain(PlainFormat(kind: .signed, bytes: 2))
        case "twos": format = .plain; let f = PlainFormat(kind: .signed, bytes: max(t.bits / 8, 1), isBig: true); coding = .plain(f); coding = isPlain(f)
        case "in24", "in32", "fl32", "fl64":
            let n = t.codec == "in24" ? 3 : t.codec == "fl64" ? 8 : 4, f = PlainFormat(kind: t.codec == "in24" || t.codec == "in32" ? .signed : .float, bytes: n, isBig: t.configuration.isEmpty)
            format = .plain; coding = .plain(f); coding = isPlain(f)
        case "lpcm", "ipcm", "fpcm": throw .unsupported
        case "ulaw", "alaw": format = .plain; let f = PlainFormat(kind: t.codec == "ulaw" ? .muLaw : .aLaw, bytes: 1); coding = .plain(f); coding = isPlain(f)
        default: throw .unsupported
        }
        guard rate > 0, channels > 0, 1...65536 ~= packets.size else { throw .damaged }
        // Times of the track are those of the sound nearly always.
        if t.scale != rate, format != .vorbis, format != .opus {
            skip = skip * rate / t.scale
            if !packets.firsts.isEmpty { for i in packets.firsts.indices { packets.firsts[i] = packets.firsts[i] * rate / t.scale } }
        }
        let all = packets.first(packets.count) - t.cut * rate / t.scale
        count = max(min(t.length.map { $0 * rate / t.scale } ?? .max, all - skip), 0)
    }

    /// Says for the packets from `first` on where each begins. `length` is for how many samples each is good.
    private mutating func measure(_ first: Int, at start: Int, _ length: (Range<Int>) -> Int) {
        packets.firsts.removeSubrange(first...)
        var at = start
        for i in first..<packets.count {
            let n = length(packets.starts[i]..<packets.ends[i])
            packets.firsts.append(at); packets.size = max(packets.size, n); at += n
        }
        packets.firsts.append(at)
    }
    private mutating func measure(_ w: inout MediaWindow, _ first: Int, _ s: VorbisSettings, at start: Int) {
        packets.size = s.long
        // Each ends in the middle of its block.
        var before = 0
        measure(first, at: start) {
            let (bytes, r) = w.take($0), n = s.size(bytes.span.bytes.extracting(r)), l = before > 0 && n > 0 ? (before + n) / 2 : 0
            if n > 0 { before = n }
            return l
        }
    }
    /// Sound in an Ogg file, or several of the same kind one after the other.
    init(ogg f: OggFile) throws(MediaError) {
        let d = f.data.span.bytes
        var w = MediaWindow(MediaSource(f.data))
        var vorbis: [(first: Int, settings: VorbisSettings)] = [], opus: [(first: Int, settings: OpusSettings)] = [], flac: FLACSettings?
        packets.firsts = [0]; coding = .vorbis([]); format = .vorbis
        for (k, start) in f.starts.enumerated() {
            let end = k + 1 < f.starts.count ? f.starts[k + 1] : f.packets.count, from = packets.count, begin = packets.firsts[from]
            guard end - start > 2, f.packets[start].count > 8 else { continue }
            let head = d.extracting(f.packets[start])
            // What the sound begins after.
            var body = start + 2
            func add(_ rate: Int, _ channels: Int, _ all: inout Self) -> Bool {
                if all.rate == 0 { all.rate = rate; all.channels = channels } else if all.rate != rate || all.channels != channels { return false }
                for p in f.packets[body..<end] { all.packets.starts.append(p.lowerBound); all.packets.ends.append(p.upperBound) }
                return true
            }
            do throws(MediaError) {
                switch head.load(fromByteOffset: 0, as: UInt8.self) {
                case 1:
                    let s = try VorbisSettings(head, setup: d.extracting(f.packets[start + 2]))
                    body += 1
                    guard opus.isEmpty, flac == nil, add(s.rate, s.channels, &self) else { continue }
                    vorbis.append((from, s)); measure(&w, from, s, at: begin)
                case 0x4F:
                    let s = try OpusSettings(head, isBox: false)
                    guard vorbis.isEmpty, flac == nil, add(48000, s.channels, &self) else { continue }
                    if opus.isEmpty { skip = s.skip; format = .opus }
                    opus.append((from, s)); measure(from, at: begin) { opusLength(d.extracting($0), s) }
                default:
                    guard head.byteCount >= 51 else { throw .short }
                    let s = FLACSettings(Bits(head, at: (17 + 10) * 8))
                    while body < end, f.packets[body].isEmpty || d.load(fromByteOffset: f.packets[body].lowerBound, as: UInt8.self) != 255 { body += 1 }
                    guard vorbis.isEmpty, opus.isEmpty, flac == nil || flac == s, add(s.rate, s.channels, &self) else { continue }
                    flac = s; format = .flac
                    measure(from, at: begin) { FLACHeader(d, at: $0.lowerBound, s)?.size ?? 0 }
                }
            } catch { if packets.starts.isEmpty { throw error }; continue }
            // The last time says how much is to be heard. A stream that was cut out of another doesn't begin with 0.
            let times = f.times.filter { $0.packet >= body && $0.packet < end }
            guard let last = times.last, let one = times.first else { continue }
            let early = times.count > 1 ? max(one.time - (packets.firsts[from + one.packet - body + 1] - begin), 0) : 0, stop = begin + max(last.time - early, 0)
            for i in from + 1..<packets.firsts.count { packets.firsts[i] = min(packets.firsts[i], stop) }
        }
        if let flac { coding = .flac(flac) } else if !opus.isEmpty { coding = .opus(opus) } else if !vorbis.isEmpty { coding = .vorbis(vorbis) } else { throw .short }
        count = max((packets.firsts.last ?? 0) - skip, 0)
    }

    /// Apple's own files, which can have sound of any kind. Nothing if it is another kind of file.
    init?(caf w: inout MediaWindow) throws(MediaError) {
        let size = w.source.count
        guard size > 12, w.word(at: 0) == 0x6361_6666 else { return nil }
        var i = 8, kind: FourLetters = "none", flags = 0, bytes = 0, bits = 0, cookie = 0..<0, table = 0..<0, start = 0, end = 0
        while i + 12 <= size {
            let (part, r) = w.take(i..<min(i + 48, size)), d = part.span.bytes.extracting(r)
            guard d.byteCount >= 12 else { break }
            let name = FourLetters(d.load(fromByteOffset: 0, as: UInt32.self, .bigEndian)), n = Int(d.load(fromByteOffset: 4, as: Int64.self, .bigEndian)), at = i + 12
            let last = n < 0 || n > size - at ? size : at + n
            if name == "desc", last - at >= 32, d.byteCount >= 44 {
                let r = Double(bitPattern: d.load(fromByteOffset: 12, as: UInt64.self, .bigEndian))
                guard 1...1e6 ~= r else { throw .damaged }
                rate = Int(r)
                func word(_ k: Int) -> Int { Int(d.load(fromByteOffset: 12 + k, as: UInt32.self, .bigEndian)) }
                kind = FourLetters(UInt32(word(8))); flags = word(12); bytes = word(16); packets.size = word(20); channels = word(24); bits = word(28)
            } else if name == "kuki" { cookie = at..<last } else if name == "pakt" { table = at..<last } else if name == "data" { start = min(at + 4, last); end = last }
            i = last
        }
        guard rate > 0, 1...64 ~= channels else { throw .damaged }
        if kind == "lpcm" || kind == "ulaw" || kind == "alaw" {
            var p = PlainFile(rate, channels, start, end)
            p.format = kind != "lpcm" ? PlainFormat(kind: kind == "ulaw" ? .muLaw : .aLaw, bytes: 1) : PlainFormat(kind: flags & 1 != 0 ? .float : .signed, bytes: bits / 8, isBig: flags & 2 == 0)
            guard bytes == p.format.bytes * channels, 1...8 ~= p.format.bytes else { throw .unsupported }
            packets = p.packets; coding = .plain(p.format); format = .plain; count = packets.firsts.last ?? 0
            return
        }
        guard packets.size > 0 else { throw .unsupported }
        let settings = w.source[cookie], set = settings.span.bytes
        switch kind {
        case "aac ": guard let s = try Self.aac(set).settings else { throw .unsupported }; coding = .aac(s); format = .aac; channels = s.channels
        case "alac": let s = try ALACSettings(set); coding = .alac(s); format = .alac; channels = s.channels
        case ".mp3", ".mp2", ".mp1": guard let h = MPEGHeader(&w, at: start) else { throw .unsupported }; coding = .mpeg(channels: h.channels); channels = h.channels; format = .mpeg
        default: throw .unsupported
        }
        var at = start
        if table.count >= 24 {
            let numbers = w.source[table]
            var b = Bits(numbers.span.bytes)
            let n = b.take(32) << 32 | b.take(32), valid = b.take(32) << 32 | b.take(32)
            skip = b.take(32); b.skip(32)
            guard n >= 0, bytes > 0 || n <= table.count else { throw .damaged }
            for _ in 0..<n {
                var size = bytes
                if size == 0 { var c = 0; repeat { c = b.take(8); size = size << 7 | c & 127 } while c > 127 && !b.isShort }
                guard size >= 0, at + size <= end else { break }
                packets.starts.append(at); packets.ends.append(at + size); at += size
            }
            count = max(min(valid, packets.count * packets.size - skip), 0)
        } else { throw .unsupported }
    }
}

/// Finds the packets of a track some at a time, in a file that isn't looked through.
struct LaterPackets: Sendable {
    /// What the first ones say about all.
    private(set) var first: PackedSound
    private let source: MediaSource, track: MovieTrack
    private var samples: MovieSamples
    /// Which sample of the sound comes next.
    private var position = 0
    /// Where in the file the sound begins, and the time of its first sample there.
    private var begin = 0, zero = 0
    /// The packet before, for coders where each ends in the middle of the next.
    private var last: MovieSample?

    init(_ source: MediaSource, _ track: MovieTrack) throws(MediaError) {
        self.source = source; self.track = track; samples = MovieSamples(track, in: source)
        var some = track
        some.samples = Self.take(&samples)
        first = try PackedSound(source, some)
        // The first packet of Vorbis has no sound yet.
        begin = some.samples[0].offset; zero = some.samples[first.format == .vorbis && some.samples.count > 1 ? 1 : 0].time
        first.count = max(Int(track.duration * Double(first.rate)), 0)
        // It begins somewhere in the middle, so that no stream begins with a certain packet.
        switch first.coding {
        case .vorbis(let s): first.coding = .vorbis(s.map { (-1, $0.settings) })
        case .opus(let s): first.coding = .opus(s.map { (-1, $0.settings) })
        default: break
        }
    }
    /// All of them.
    func all() throws(MediaError) -> SoundFile { try SoundFile(source, track.withSamples(in: source)) }

    private static func take(_ samples: inout MovieSamples) -> [MovieSample] {
        var some: [MovieSample] = []
        while some.count < 128, let s = samples.next() { some.append(s) }
        // How long each is follows from when the next one begins, as far as nothing else says so.
        for i in some.indices.dropLast() where some[i].duration == 0 { some[i].duration = max(some[i + 1].time - some[i].time, 0) }
        if some.count > 1, some[some.count - 1].duration == 0 { some[some.count - 1].duration = some[some.count - 2].duration }
        return some
    }
    /// The next ones, or nothing at the end.
    mutating func next() -> Packets? {
        var some = track
        some.samples = Self.take(&samples)
        guard let end = some.samples.last else { return nil }
        if let last { some.samples.insert(last, at: 0) }
        guard var p = try? PackedSound(source, some).packets, p.count > (last == nil ? 0 : 1) else { return nil }
        if last != nil { p.starts.removeFirst(); p.ends.removeFirst(); p.firsts.removeFirst() }
        if first.format == .vorbis { last = end }
        let from = p.first(0)
        p.firsts = (0...p.count).map { p.first($0) - from + position }
        p.size = max(p.size, 1); p.before = position / p.size
        position = p.first(p.count)
        return p
    }
    /// Packets from some before a sample on, as many as are needed to be right when it comes.
    mutating func packets(at sample: Int) -> Packets {
        let scale = Double(track.scale) / Double(first.rate), early = first.rate / 2
        var search = samples
        search.seek(to: Int(Double(max(sample - early, 0)) * scale))
        // Times are only as exact as the file has them. Packets begin where others end.
        guard var s = search.next() else { return Packets(size: first.packets.size) }
        let isAtStart = s.offset == begin
        if first.format == .vorbis { last = nil; s = search.next() ?? s }
        let grid = switch first.format { case .opus: 120; case .aac, .mpeg, .alac, .flac: max(first.packets.size, 1); default: 1 }
        position = isAtStart ? 0 : max(Int((Double(s.time - zero) / scale / Double(grid)).rounded()) * grid, 0)
        samples.seek(to: Int(Double(max(sample - early, 0)) * scale))
        guard var all = next() else { return Packets(size: first.packets.size) }
        while all.firsts[all.count] <= sample, let more = next() {
            // What is far before it isn't needed.
            if more.firsts[0] < sample - early { all = more; continue }
            all.starts += more.starts; all.ends += more.ends; all.firsts.removeLast(); all.firsts += more.firsts; all.size = max(all.size, more.size)
        }
        return all
    }
}

extension MediaWindow {
    /// The number that four bytes are, or 0 behind the end.
    mutating func word(at i: Int) -> UInt32 { let (bytes, r) = take(i..<i + 4); return r.count < 4 ? 0 : bytes.span.bytes.load(fromByteOffset: r.lowerBound, as: UInt32.self, .bigEndian) }
}
extension MPEGHeader {
    init?(_ w: inout MediaWindow, at i: Int) { let (bytes, r) = w.take(i..<i + 4); self.init(bytes.span.bytes.extracting(r), at: 0) }
}
