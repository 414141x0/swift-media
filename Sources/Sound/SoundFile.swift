// Sound/SoundFile.swift
// A file with sound in it, of whatever kind.

internal import _Concurrency
public import MediaBits
public import Movies

public enum SoundFormat: Sendable, CaseIterable {
    /// MP3, and the older layers of the same standard.
    case mpeg
    case aac, flac, alac, vorbis, opus
    /// WAV, AIFF and AU: sound that isn't compressed, or only as telephones do.
    case plain
}

public struct SoundFile: Sendable {
    public let format: SoundFormat
    public let rate: Int, channels: Int
    /// How many samples each channel has.
    public let count: Int
    public var duration: Double { Double(count) / Double(rate) }
    let data: [UInt8], packets: Packets, coding: Coding
    /// How many samples come before what was recorded.
    let skip: Int

    /// Reads what there is, but no sound yet.
    public init(_ data: [UInt8]) throws(MediaError) {
        if Movie.canRead(data.span) {
            guard let t = try Movie(data.span).tracks.first(where: { $0.kind == .sound }) else { throw .unsupported }
            self = try SoundFile(data, t)
            return
        }
        if let f = OggFile(data.span) {
            let s = try PackedSound(ogg: f)
            self.data = f.data; packets = s.packets; format = s.format; coding = s.coding; rate = s.rate; channels = s.channels; skip = s.skip; count = s.count
            return
        }
        self.data = data
        let d = data.span.bytes
        if let f = try PlainFile(d) {
            packets = f.packets; format = .plain; coding = .plain(f.format); rate = f.rate; channels = f.channels; skip = 0; count = packets.firsts.last ?? 0
        } else if let f = try PackedSound(caf: d) {
            packets = f.packets; format = f.format; coding = f.coding; rate = f.rate; channels = f.channels; skip = f.skip; count = f.count
        } else if let f = try FLACFrames(d) {
            packets = f.packets; format = .flac; coding = .flac(f.settings); rate = f.settings.rate; channels = f.settings.channels; skip = 0; count = f.count
        } else if let f = try? ADTSFrames(d) {
            packets = f.packets; format = .aac; coding = .aac(f.settings); rate = f.settings.rate; channels = f.settings.channels; skip = 0; count = packets.count * 1024
        } else {
            let f = try MPEGFrames(d)
            packets = Packets(starts: f.starts, ends: f.ends, size: f.header.samples); format = .mpeg; coding = .mpeg(channels: f.header.channels)
            rate = f.header.rate; channels = f.header.channels; skip = f.skip; count = f.length ?? max(packets.count * packets.size - f.skip, 0)
        }
    }
    /// The sound of a film, of which `data` is the whole file.
    public init(_ data: [UInt8], _ track: MovieTrack) throws(MediaError) {
        let f = try PackedSound(data.span.bytes, track)
        self.data = data; packets = f.packets; format = f.format; coding = f.coding; rate = f.rate; channels = f.channels; skip = f.skip; count = f.count
    }
    /// The samples of a range, or all of them.
    public func samples(_ range: Range<Int>? = nil) -> Samples {
        let r = (range ?? 0..<count).clamped(to: 0..<count)
        var reader = SoundReader(self), all = [Float](repeating: 0, count: r.count * channels), out = all.mutableSpan
        if r.lowerBound > 0 { reader.seek(to: r.lowerBound) }
        reader.read(into: &out)
        return Samples(rate: rate, channels: channels, values: all)
    }
    /// All samples, decoded in several places at the same time.
    public func concurrentSamples() async -> Samples {
        // Places are cut where packets begin, so that little is decoded twice.
        let n = min(12, packets.count / 32 + 1)
        let cuts = (0...n).map { $0 == 0 ? 0 : $0 == n ? count : min(max(packets.first(packets.count * $0 / n) - skip, 0), count) }
        let parts = await withTaskGroup(of: (Int, [Float]).self) { group in
            for i in 0..<n { group.addTask { (i, samples(cuts[i]..<max(cuts[i + 1], cuts[i])).values) } }
            var all = [[Float]](repeating: [], count: n)
            for await (i, p) in group { all[i] = p }
            return all
        }
        var all: [Float] = []
        all.reserveCapacity(count * channels)
        for p in parts { all += p }
        return Samples(rate: rate, channels: channels, values: all)
    }
}
