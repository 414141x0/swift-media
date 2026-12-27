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
    init(_ d: RawSpan, _ t: MovieTrack) throws(MediaError) {
        rate = t.rate; channels = t.channels; skip = max(t.start, 0)
        guard let first = t.samples.first, t.scale > 0 else { throw .short }
        for s in t.samples where s.offset >= 0 && s.size >= 0 && s.offset + s.size <= d.byteCount { packets.starts.append(s.offset); packets.ends.append(s.offset + s.size); packets.firsts.append(s.time) }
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
                p.starts.append(a); p.ends.append(min(a + bytes, d.byteCount)); p.firsts.append(at)
                at += bytes / n; p.size = max(p.size, bytes / n)
                i += 1
            }
            p.firsts.append(at)
            packets = p
            return .plain(f)
        }
        switch t.codec {
        case "mp4a":
            let (kind, settings) = try Self.aac(t.configuration.span.bytes)
            if kind == 0x69 || kind == 0x6B || settings == nil && t.configuration.isEmpty {
                guard let h = MPEGHeader(d, at: first.offset) else { throw .unsupported }
                rate = h.rate; channels = h.channels; coding = .mpeg(channels: h.channels); format = .mpeg; packets.size = h.samples; packets.firsts = []
            } else {
                guard let settings else { throw .unsupported }
                rate = settings.rate; channels = settings.channels; coding = .aac(settings); format = .aac; packets.size = 1024; packets.firsts = []
            }
        case "alac": let s = try ALACSettings(t.configuration.span.bytes); rate = s.rate; channels = s.channels; coding = .alac(s); format = .alac; packets.size = s.size
        case "fLaC":
            var b = Bits(t.configuration.span.bytes, at: 64 + 80)
            let s = FLACSettings(rate: b.take(20), channels: b.take(3) + 1, bits: b.take(5) + 1)
            rate = s.rate; channels = s.channels; coding = .flac(s); format = .flac; packets.size = t.samples.reduce(0) { max($0, $1.duration) }
        case ".mp3": guard let h = MPEGHeader(d, at: first.offset) else { throw .unsupported }; rate = h.rate; channels = h.channels; coding = .mpeg(channels: h.channels); format = .mpeg; packets.size = h.samples; packets.firsts = []
        case "sowt": format = .plain; coding = .plain(PlainFormat(kind: .signed, bytes: 2)); coding = isPlain(PlainFormat(kind: .signed, bytes: 2))
        case "twos": format = .plain; let f = PlainFormat(kind: .signed, bytes: max(t.bits / 8, 1), isBig: true); coding = .plain(f); coding = isPlain(f)
        case "in24", "in32", "fl32", "fl64":
            let n = t.codec == "in24" ? 3 : t.codec == "fl64" ? 8 : 4, f = PlainFormat(kind: t.codec == "in24" || t.codec == "in32" ? .signed : .float, bytes: n, isBig: t.configuration.isEmpty)
            format = .plain; coding = .plain(f); coding = isPlain(f)
        case "lpcm", "ipcm", "fpcm": throw .unsupported
        case "ulaw", "alaw": format = .plain; let f = PlainFormat(kind: t.codec == "ulaw" ? .muLaw : .aLaw, bytes: 1); coding = .plain(f); coding = isPlain(f)
        default: throw .unsupported
        }
        guard rate > 0, channels > 0, packets.size > 0 else { throw .damaged }
        // Times of the track are those of the sound nearly always.
        if t.scale != rate {
            skip = skip * rate / t.scale
            if !packets.firsts.isEmpty { for i in packets.firsts.indices { packets.firsts[i] = packets.firsts[i] * rate / t.scale } }
        }
        let all = packets.first(packets.count)
        count = max(min(t.length.map { $0 * rate / t.scale } ?? .max, all - skip), 0)
    }

    /// Apple's own files, which can have sound of any kind. Nothing if it is another kind of file.
    init?(caf d: RawSpan) throws(MediaError) {
        guard d.byteCount > 12, d.load(fromByteOffset: 0, as: UInt32.self, .bigEndian) == 0x6361_6666 else { return nil }
        var i = 8, kind: FourLetters = "none", flags = 0, bytes = 0, bits = 0, cookie = 0..<0, table = 0..<0, start = 0, end = 0
        while i + 12 <= d.byteCount {
            let name = FourLetters(d.load(fromByteOffset: i, as: UInt32.self, .bigEndian)), n = Int(d.load(fromByteOffset: i + 4, as: Int64.self, .bigEndian)), at = i + 12
            let last = n < 0 || n > d.byteCount - at ? d.byteCount : at + n
            if name == "desc", last - at >= 32 {
                let r = Double(bitPattern: d.load(fromByteOffset: at, as: UInt64.self, .bigEndian))
                guard 1...1e6 ~= r else { throw .damaged }
                rate = Int(r)
                func word(_ k: Int) -> Int { Int(d.load(fromByteOffset: at + k, as: UInt32.self, .bigEndian)) }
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
        let set = d.extracting(cookie)
        switch kind {
        case "aac ": guard let s = try Self.aac(set).settings else { throw .unsupported }; coding = .aac(s); format = .aac; channels = s.channels
        case "alac": let s = try ALACSettings(set); coding = .alac(s); format = .alac; channels = s.channels
        case ".mp3", ".mp2", ".mp1": guard let h = MPEGHeader(d, at: start) else { throw .unsupported }; coding = .mpeg(channels: h.channels); channels = h.channels; format = .mpeg
        default: throw .unsupported
        }
        var at = start
        if table.count >= 24 {
            var b = Bits(d, at: table.lowerBound * 8)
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
