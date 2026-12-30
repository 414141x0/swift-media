// Sound/Packets.swift
// What all files come down to: pieces of data, and what makes sound out of them.

import MediaBits
import Movies

/// Pieces of a file that are decoded one after the other.
struct Packets: Sendable {
    var starts: [Int] = [], ends: [Int] = []
    /// How many samples each channel gets from one, or from the longest one.
    var size: Int
    /// Which sample each begins with, if they aren't all as long.
    var firsts: [Int] = []
    /// How many there were before them that aren't here any more.
    var before = 0

    var count: Int { starts.count }
    func first(_ i: Int) -> Int { firsts.isEmpty ? i * size : i < firsts.count ? firsts[i] : firsts[firsts.count - 1] + size }
    /// The one that has a sample.
    func index(of sample: Int) -> Int {
        if firsts.isEmpty { return min(sample / size, max(count - 1, 0)) }
        var a = 0, b = firsts.count
        while a + 1 < b { let m = (a + b) / 2; if firsts[m] <= sample { a = m } else { b = m } }
        return a
    }
}

/// Something too large for the stack of a task.
final class Boxed<Value: ~Copyable> { var value: Value; init(_ v: consuming Value) { value = v } }

/// How the packets are coded.
enum Coding: Sendable { case mpeg(channels: Int), aac(AACSettings), flac(FLACSettings), alac(ALACSettings), plain(PlainFormat)
    /// The streams of a file that follow each other, and the packets that they begin with.
    case vorbis([(first: Int, settings: VorbisSettings)])
    case opus([(first: Int, settings: OpusSettings)])
}

/// Reads the sound of a file from any place on, as much at a time as is needed. It keeps what later parts need of earlier ones.
public struct SoundReader: ~Copyable {
    private var packets: Packets, later: LaterPackets?
    private let coding: Coding, skip: Int
    public let channels: Int
    /// How many samples of each channel there are.
    public let count: Int
    private var window: MediaWindow
    /// The next sample.
    public private(set) var position = 0

    private var mpeg: MP3Decoder?, aac: AACDecoder?, flac: FLACDecoder?, alac: ALACDecoder?, vorbis: Boxed<VorbisDecoder>?, opus: Boxed<OpusDecoder>?
    /// The packet that is decoded next, and the samples that the last one had. Those from `used` on weren't given out yet.
    private var next = 0, rest: [Float] = [], used = 0

    public init(_ file: SoundFile) {
        // What belongs to a film is among its pictures, a few packets at a time.
        window = MediaWindow(file.source, size: 1 << 14); packets = file.packets; later = file.later; coding = file.coding; skip = file.skip; channels = file.channels; count = file.count
        seek(to: 0)
    }

    /// Goes on with another sample.
    public mutating func seek(to sample: Int) {
        position = min(max(sample, 0), count)
        if later != nil { packets = later!.packets(at: position + skip) }
        rest.removeAll(keepingCapacity: true); used = 0
        let target = position + skip, wanted = packets.index(of: target)
        mpeg = nil; aac = nil; flac = nil; alac = nil; vorbis = nil; opus = nil
        next = wanted
        switch coding {
        case .mpeg:
            mpeg = MP3Decoder()
            // A frame is mixed with the one before, and that can have its bits in up to 511 bytes before it.
            next = max(wanted - 1, 0)
            var n = 0
            while next > 0, n < 511 { next -= 1; n += max(packets.ends[next] - packets.starts[next] - 38, 0) }
        case .aac(let s): aac = AACDecoder(s); next = max(wanted - 1, 0)
        case .flac(let s): flac = FLACDecoder(s)
        case .alac(let s): alac = ALACDecoder(s)
        case .vorbis: next = max(wanted - 1, 0)
        case .opus: while next > 0, packets.first(wanted) - packets.first(next) < 9600 { next -= 1 }
        case .plain: break
        }
        // What comes before is thrown away.
        rest.reserveCapacity(packets.size * channels)
        while next < wanted { decodeRest() }
        if wanted < packets.count, target > packets.first(wanted) { decodeRest(); used = (target - packets.first(wanted)) * channels }
        else { rest.removeAll(keepingCapacity: true) }
    }
    private mutating func decodeRest() {
        let n = (packets.first(next + 1) - packets.first(next)) * channels
        var all: [Float] = []
        swap(&all, &rest)
        if all.count != n { all = [Float](repeating: 0, count: n) } else if case .plain = coding {} else { for i in all.indices { all[i] = 0 } }
        var out = all.mutableSpan
        decode(&out, at: 0)
        swap(&all, &rest)
        used = 0
    }
    /// Finds more packets, and forgets those that were decoded. Returns false if there are none.
    private mutating func readOn() -> Bool {
        guard later != nil, let more = later!.next() else { return false }
        packets = more; next = 0
        return true
    }
    /// The next packet. One that is damaged is silent.
    private mutating func decode(_ out: inout MutableSpan<Float>, at start: Int) {
        let (bytes, r) = window.take(packets.starts[next]..<packets.ends[next]), d = bytes.span.bytes.extracting(r)
        switch coding {
        case .mpeg(let channels): if let h = MPEGHeader(d, at: 0), h.channels == channels { _ = mpeg?.decode(d, h, into: &out, at: start) }
        case .aac: _ = aac?.decode(d, number: next &+ packets.before, into: &out, at: start)
        case .flac: _ = flac?.decode(d, count: packets.first(next + 1) - packets.first(next), into: &out, at: start)
        case .alac: _ = alac?.decode(d, count: packets.first(next + 1) - packets.first(next), into: &out, at: start)
        case .vorbis(let all):
            if let s = all.last(where: { $0.first <= next }), vorbis == nil || s.first == next { vorbis = Boxed(VorbisDecoder(s.settings)) }
            _ = vorbis?.value.decode(d, count: packets.first(next + 1) - packets.first(next), into: &out, at: start)
        case .opus(let all):
            if let s = all.last(where: { $0.first <= next }), opus == nil || s.first == next { opus = Boxed(OpusDecoder(s.settings)) }
            _ = opus?.value.decode(d, count: packets.first(next + 1) - packets.first(next), into: &out, at: start)
        case .plain(let f): f.decode(d, into: &out, at: start)
        }
        next += 1
    }

    /// Fills `out` with the samples that follow, those of all channels next to each other.
    /// - Returns: How many samples each channel got. It is less than there is room for only at the end.
    @discardableResult public mutating func read(into out: inout MutableSpan<Float>) -> Int {
        let wanted = min(out.count / channels, count - position)
        var made = 0
        while made < wanted {
            if used < rest.count {
                let n = min(rest.count - used, (wanted - made) * channels)
                for i in 0..<n { out[made &* channels &+ i] = rest[used &+ i] }
                used += n; made += n / channels
            } else if next >= packets.count, !readOn() {
                // The file says that there is more than there is.
                for i in made * channels..<wanted * channels { out[i] = 0 }
                made = wanted
            } else if wanted - made >= packets.first(next + 1) - packets.first(next) {
                let n = packets.first(next + 1) - packets.first(next)
                decode(&out, at: made * channels)
                made += n
            } else { decodeRest() }
        }
        position += wanted
        return wanted
    }
}
