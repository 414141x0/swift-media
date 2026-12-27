// Sound/SoundWriter.swift
// Sound for films and for files of its own.

internal import _Concurrency
import MediaBits
public import Movies
import Parallel

extension Samples {
    /// How sound is written.
    public enum Coding: Sendable {
        /// Advanced Audio Coding, which leaves out what isn't heard. 128,000 bits a second are good for two channels, and 192,000 are hard to tell from the original.
        case aac(bitsPerSecond: Int)
        /// The Free Lossless Audio Codec, which loses nothing.
        case flac(FLACDepth)
    }

    /// A track for a `MovieWriter`, and its data.
    public func track(_ coding: Coding) async -> (track: MovieTrack, data: [UInt8]) {
        var t = MovieTrack(), packets: [[UInt8]], size = 1024
        t.kind = .sound; t.rate = rate; t.scale = rate; t.channels = channels; t.bits = 16
        switch coding {
        case .aac(let bits):
            let s = AACSettings(rate: rate, channels: channels).bytes
            packets = await aac(bits)
            let most = packets.reduce(0) { max($0, $1.count) }, mean = packets.reduce(0) { $0 + $1.count } * 8 * rate / max(packets.count * 1024, 1)
            t.codec = "mp4a"
            // Boxes in boxes: what the stream is, how it is decoded, and what the decoder has to know.
            var b = BitWriter()
            b.put(0, 32); b.put(3, 8); b.put(23 + s.count, 8); b.put(0, 24); b.put(4, 8); b.put(15 + s.count, 8); b.put(0x40, 8); b.put(0x15, 8); b.put(most, 24)
            b.put(most * 8 * rate / 1024, 32); b.put(mean, 32); b.put(5, 8); b.put(s.count, 8)
            for v in s { b.put(Int(v), 8) }
            b.put(6, 8); b.put(1, 8); b.put(2, 8)
            t.configuration = b.bytes
            // The first frame has only what the second one needs.
            t.start = 1024; t.length = count
        case .flac(let depth):
            let (head, frames) = await concurrentFrames(depth)
            packets = frames; size = FLACWriter.size
            t.codec = "fLaC"; t.bits = depth.rawValue
            t.configuration = [0, 0, 0, 0] + head
            t.length = count
        }
        var data: [UInt8] = []
        data.reserveCapacity(packets.reduce(0) { $0 + $1.count })
        for (i, p) in packets.enumerated() {
            let n = if case .flac = coding { min(size, count - i * size) } else { size }
            t.samples.append(MovieSample(offset: data.count, size: p.count, time: i * size, shown: i * size, duration: n, isKey: true))
            data += p
        }
        return (t, data)
    }
    /// An M4A file.
    public func m4a(_ coding: Coding = .aac(bitsPerSecond: 160_000)) async -> [UInt8] {
        var w = MovieWriter()
        let (track, data) = await track(coding)
        w.add(track, from: data)
        return w.file()
    }

    private func aac(_ bits: Int) async -> [[UInt8]] {
        let frames = (count + 1023) / 1024 + 1, kinds = await AACWriter.kinds(self, frames: frames)
        // How much noise there may be is the same everywhere, so that all sounds equally good. A few frames say how much gives the size that is wanted.
        let probes = min(frames, 256), wanted = Double(bits) * 1024 / Double(rate) / 8
        var probe = wanted, all: [[UInt8]] = []
        for _ in 0..<3 {
            var low: Float = -4, high: Float = 5
            for _ in 0..<11 {
                let less = (low + high) / 2, made = await write(bits, kinds, (0..<probes).map { $0 * frames / probes }, less)
                if Double(made.reduce(0) { $0 + $1.count }) > probe * Double(probes) { low = less } else { high = less }
            }
            all = await write(bits, kinds, Array(0..<frames), high)
            // What the few frames didn't know.
            let made = Double(all.reduce(0) { $0 + $1.count }) / Double(frames)
            if made < wanted * 1.01, made > wanted * 0.98 || high == -4 { break }
            probe *= wanted / made
        }
        return all
    }
    private func write(_ bits: Int, _ kinds: [UInt8], _ frames: [Int], _ less: Float) async -> [[UInt8]] {
        let rate = rate, channels = channels
        return await (0..<(frames.count + 31) / 32).concurrentMap { k in
            var w = AACWriter(rate: rate, channels: channels, bitsPerSecond: bits)
            return frames[k * 32..<min(k * 32 + 32, frames.count)].map { i in
                // Small differences count most where there is little noise.
                var less = less > 0 ? less * less : less
                while true {
                    let d = w.write(self, i, kinds: kinds, less: less)
                    // Decoders have room for so much.
                    if d.count <= 768 * channels { return d }
                    less += 1
                }
            }
        }.flatMap { $0 }
    }
}
