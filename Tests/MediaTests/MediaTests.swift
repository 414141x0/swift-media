// MediaTests.swift
// Small files that common programs wrote. What must come out is known from a formula, or from another decoder.

import Film
import Foundation
import MediaBits
import Movies
import Sound
import Testing

func file(_ name: String) throws -> [UInt8] {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Files"))
    return [UInt8](try Data(contentsOf: url))
}

@Suite struct SoundTests {
    /// The sound in all files: triangles with whole numbers, so that it can be made again.
    static let tone: [Int] = {
        func triangle(_ n: Int, _ length: Int, _ height: Int) -> Int { let x = n % length; return height * 4 * min(x, length - x) / length - height }
        return (0..<12000).flatMap { [triangle($0, 100, 6000) + triangle($0, 37, 1500), triangle($0, 147, 7000)] }
    }()

    @Test(arguments: ["tone.wav", "tone.aiff", "tone.flac", "tone-alac.m4a", "tone.caf", "tone.oga"]) func `what is exact stays exact`(_ name: String) throws {
        let s = try SoundFile(file(name)).samples()
        #expect(s.rate == 44100 && s.channels == 2)
        #expect(s.values == Self.tone.map { Float($0) / 32768 })
    }
    @Test(arguments: [("tone.mp3", 0.006), ("tone.m4a", 0.006), ("tone.au", 0.006), ("tone.ogg", 0.02)]) func `what is smaller sounds the same`(_ name: String, _ most: Float) throws {
        let s = try SoundFile(file(name)).samples()
        #expect(s.channels == 2 && s.count >= 12000)
        var error: Float = 0
        for i in 2000..<20000 { error += abs(s.values[i] - Float(Self.tone[i]) / 32768) }
        #expect(error / 18000 < most, "\(name): \(error / 18000)")
    }
    @Test(arguments: ["tone.mp3", "tone.m4a", "tone.flac", "tone-alac.m4a", "tone.ogg", "tone.oga"]) func `any part is like the whole`(_ name: String) async throws {
        let f = try SoundFile(file(name)), all = f.samples(), part = f.samples(5000..<7000)
        #expect(part.values == Array(all.values[10000..<14000]))
        #expect(await f.concurrentSamples() == all)
    }
    /// Opus always has 48000 samples a second, so this one is compared at the places that both have.
    @Test(arguments: ["tone.opus", "tone.webm"]) func `opus sounds the same`(_ name: String) async throws {
        let f = try SoundFile(file(name)), all = f.samples()
        #expect(all.rate == 48000 && all.channels == 2 && all.count == 13062)
        var error: Float = 0
        for i in 10..<70 { for c in 0..<2 { error += abs(all.values[(i * 160) * 2 + c] - Float(Self.tone[(i * 147) * 2 + c]) / 32768) } }
        #expect(error / 120 < 0.02, "\(error / 120)")
        // What was heard before fades from memory, but is never quite gone.
        let part = f.samples(8000..<10000)
        #expect(zip(part.values, all.values[16000...]).allSatisfy { abs($0 - $1) < 0.002 })
        #expect(await f.concurrentSamples().count == all.count)
    }
    @Test(arguments: [0.5, 1, 1.5, 2]) func `another speed has the same key`(_ speed: Double) throws {
        // A wave with 441 turns a second.
        let wave = Samples(rate: 44100, channels: 1, values: (0..<88200).map { Float(0.5 * sin(Double($0) * 2 * .pi / 100)) })
        let f = try SoundFile(wave.wav(.float32))
        var r = SoundReader(f), s = Stretcher(rate: 44100, channels: 1, speed: speed), out: [Float] = []
        while case let p = s.next(&r), !p.isEmpty { out += p }
        #expect(abs(Double(out.count) * speed / 88200 - 1) < 0.03)
        let turns = (3000..<out.count - 3000).count { out[$0 - 1] < 0 && out[$0] >= 0 }
        #expect(abs(Double(turns) * 100 / Double(out.count - 6000) - 1) < 0.02)
        #expect(out[3000..<out.count - 3000].allSatisfy { abs($0) < 0.52 })
        // It never gets quiet, as it would if waves met that aren't alike.
        for i in stride(from: 3000, to: out.count - 3100, by: 100) { #expect(out[i..<i + 100].max()! > 0.45) }
    }
    @Test func `a file that is written can be read`() throws {
        let s = Samples(rate: 48000, channels: 1, values: (0..<1000).map { Float($0 - 500) / 1024 })
        for d in [Samples.Depth.int16, .int24, .float32] {
            let back = try SoundFile(s.wav(d)).samples()
            #expect(back.rate == 48000 && back.channels == 1)
            #expect(back.values == s.values)
        }
    }
}

@Suite struct FilmTests {
    /// A number for all that a film shows.
    static func sum(_ name: String) throws -> (count: Int, sum: UInt64) {
        var film = try FilmReader(file(name)), h: UInt64 = 0xCBF2_9CE4_8422_2325, n = 0
        func add(_ v: UInt8) { h = (h ^ UInt64(v)) &* 0x100_0000_01B3 }
        while let p = try film.next() {
            #expect(p.width == 176 && p.height == 144)
            n += 1
            for c in 0..<3 { for v in p.fullNumbers(c) { add(UInt8(truncatingIfNeeded: v)); if p.bits > 8 { add(UInt8(v >> 8)) } } }
        }
        return (n, h)
    }
    @Test(arguments: [("high.mp4", 0x3a72_8172_0e71_3a7d), ("base.264", 0xd9c2_2da8_d84c_b089), ("pairs.264", 0x124e_9d32_6845_d9c7), ("fields.264", 0x4cf2_7042_f8b6_89ea), ("ten.264", 0x504f_8901_08a0_2bf3), ("wide.264", 0x299e_a322_a0f9_a96c), ("full.264", 0x58a3_c544_8a1d_1766), ("exact.264", 0x0eea_5934_e9a7_0dba), ("main.mp4", 0xb059_41f0_ee3f_4fd6), ("fine.265", 0x3ac8_bfef_2629_ecc4), ("vp8.webm", 0xa527_f70d_3ba0_c658), ("vp9.webm", 0xb336_0c13_feb8_c14e), ("vp9fine.webm", 0xaaf5_6356_4c4c_3df4), ("av1.webm", 0x5304_2bf6_3a8c_b0af), ("av1fine.mkv", 0x8733_4640_b31c_e713)] as [(String, UInt64)])
    func `every pixel is right`(_ name: String, _ sum: UInt64) throws {
        let f = try Self.sum(name)
        #expect(f.count == 12)
        #expect(f.sum == sum)
    }
    @Test(arguments: ["high.mp4", "main.mp4", "vp8.webm", "vp9.webm", "vp9fine.webm", "av1.webm", "av1fine.mkv"]) func `a film goes on from any time`(_ name: String) throws {
        var film = try FilmReader(file(name))
        var all: [Picture] = []
        while let p = try film.next() { all.append(p) }
        #expect(zip(all, all.dropFirst()).allSatisfy { $0.time < $1.time })
        for i in [10, 3, 0] {
            film.seek(to: all[i].time)
            let p = try #require(try film.next())
            #expect(p.time == all[i].time && p.brightness == all[i].brightness)
        }
    }
    /// Every number of a picture, and when it is shown.
    static func content(_ p: Picture) -> [Int] { (0..<3).flatMap { p.fullNumbers($0).map(Int.init) } + [p.time] }
    @Test(arguments: ["high.mp4", "base.264", "pairs.264", "fields.264", "ten.264", "wide.264", "full.264", "exact.264", "main.mp4", "fine.265", "vp8.webm", "vp9.webm", "vp9fine.webm", "av1.webm", "av1fine.mkv"], [1, 3, 12]) func `many cores make the same as one`(_ name: String, _ workers: Int) async throws {
        var one = try FilmReader(file(name)), many = try FilmReader(file(name)), all: [[Int]] = [], k = 0
        while let p = try one.next() { all.append(Self.content(p)) }
        try await many.forEach(workers: workers) { p in #expect(Self.content(p) == all[k]); k += 1; return true }
        #expect(k == all.count)
    }
    /// `mix` is what a shader does, so both have to come to the same.
    @Test(arguments: ["full.264", "exact.264"]) func `pixels are what the mix of their numbers gives`(_ name: String) throws {
        var film = try FilmReader(file(name))
        let p = try #require(try film.next()), all = p.pixels(), planes = (0..<3).map { p.fullNumbers($0) }, mix = p.mix
        #expect(p.colorWidth == p.width && p.colorHeight == p.height)
        for i in 0..<p.width * p.height {
            let v = SIMD4(Float(planes[0][i]), Float(planes[1][i]), Float(planes[2][i]), 1)
            for (k, row) in [mix.red, mix.green, mix.blue].enumerated() { #expect(abs(min(max((row * v).sum() * 255, 0), 255) - Float(all[i * 4 + k])) <= 1) }
        }
    }
    @Test func `whoever stops can go on`() async throws {
        var film = try FilmReader(file("high.mp4")), times: [Int] = [], all: [Int] = []
        try await film.forEach { all.append($0.time); return true }
        film.seek(to: 0)
        while times.count < all.count { let before = times.count; try await film.forEach(workers: 4) { times.append($0.time); return times.count - before < 5 } }
        #expect(times == all)
    }
    @Test(arguments: ["high.mp4", "wide.264", "full.264", "main.mp4", "vp8.webm", "vp9.webm", "vp9fine.webm", "av1.webm", "av1fine.mkv"]) func `the parts of a picture are the picture`(_ name: String) throws {
        var film = try FilmReader(file(name))
        let p = try #require(try film.next()), size = p.bytesPerNumber
        var planes = [[UInt16]](repeating: [], count: 3)
        p.forEachPart { plane, rows, numbers, step in
            let w = plane > 0 ? p.colorWidth : p.width
            #expect(planes[plane].count == rows.lowerBound * w)
            for r in 0..<rows.count { for x in 0..<w { let i = r * step + x * size; planes[plane].append(size == 1 ? UInt16(numbers.load(fromByteOffset: i, as: UInt8.self)) : numbers.load(fromByteOffset: i, as: UInt16.self)) } }
        }
        for k in 0..<3 { #expect(planes[k] == p.fullNumbers(k)) }
    }
    @Test func `captions are read`() {
        let all = Caption.all(in: "1\r\n00:00:01,500 --> 00:00:02,000\r\nOne <i>and</i>\r\ntwo &amp; three\r\n\r\n2\r\n01:00:00,000 --> 01:00:01,250\r\nLater\r\n")
        #expect(all == [Caption(start: 1.5, end: 2, text: "One and\ntwo & three"), Caption(start: 3600, end: 3601.25, text: "Later")])
        #expect(Caption.all(in: "WEBVTT\n\nintro\n00:01.000 --> 00:02.000 align:start\nHi") == [Caption(start: 1, end: 2, text: "Hi")])
    }
    @Test func `colours are made on one core as on several`() async throws {
        var film = try FilmReader(file("main.mp4"))
        let p = try #require(try film.next()), a = p.pixels()
        #expect(a.count == 176 * 144 * 4)
        #expect(await p.concurrentPixels() == a)
    }
}

@Suite struct StillTests {
    @Test func `a photo is turned upright and can be seen through`() async throws {
        let s = try Still(file("turned.heic")), p = try s.pixels()
        #expect(s.width == 203 && s.height == 301 && s.hasAlpha && s.details != nil)
        #expect(try await s.concurrentPixels() == p)
        // It lies on its side in the file: what was at the bottom left is now at the top left.
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(p[(y * 203 + x) * 4..<(y * 203 + x + 1) * 4]) }
        let opaque = pixel(20, 20), clear = pixel(195, 5)
        #expect(opaque[0] > 240 && opaque[1] < 70 && opaque[3] == 255)
        #expect(clear[3] == 0)
    }
}

extension StillTests {
    @Test func `a picture of the newer kind is read as well`() async throws {
        let s = try Still(file("clear.avif")), p = try s.pixels()
        #expect(s.width == 202 && s.height == 150 && s.hasAlpha && p.count == 202 * 150 * 4)
        #expect(try await s.concurrentPixels() == p)
        #expect(p[(75 * 202 + 20) * 4 + 3] == 255 && p[(75 * 202 + 180) * 4 + 3] == 0)
    }
}

@Suite struct DamageTests {
    @Test func `blocks can come from far outside of a picture`() throws {
        // The motion in this one is damaged, so that large blocks begin where there is nothing any more.
        var film = try FilmReader(file("far.mkv")), n = 0
        while try film.next() != nil { n += 1 }
        #expect(n == 20)
    }
    /// A film that is read when it is its turn, from a place that gives a little at a time, is the same as one that is there as a whole.
    @Test(arguments: ["later-vorbis.mkv", "later-opus.mkv", "high.mp4", "main.mp4", "vp9.webm", "av1.webm", "tone.m4a", "tone.webm", "tone.caf", "tone.wav"]) func `pieces are the same as all`(_ name: String) throws {
        let d = try file(name), pieces = MediaSource(count: d.count) { Array(d[$0]) }
        let all = try? Movie(d), later = try? Movie(pieces, samples: .later)
        for (a, b) in zip(all?.tracks ?? [], later?.tracks ?? []) {
            #expect(a.captions(in: d) == b.captions(in: pieces))
            #expect(a.samples == b.withSamples(in: pieces).samples)
        }
        if name.hasPrefix("later") { #expect(all?.tracks.contains { $0.captions(in: d).map(\.start) == [1, 4.5, 9] } == true) }
        if let a = try? SoundFile(d) {
            let b = try SoundFile(pieces), whole = a.samples().values, begin = b.samples(0..<4000).values, at = a.count / 2, middle = b.samples(at..<at + 2000).values
            #expect(abs(a.count - b.count) < a.rate / 20)
            #expect(begin == Array(whole.prefix(4000 * a.channels)))
            #expect(zip(middle, whole[(at * a.channels)...]).allSatisfy { abs($0 - $1) < 0.02 })
        }
        guard let track = later?.tracks.first(where: { $0.kind == .picture }) else { return }
        var f = try FilmReader(d), g = try FilmReader(pieces, track)
        for t in [0, 0.7, 0.1] {
            let place = Int(t * track.duration * Double(track.scale))
            f.seek(to: place); g.seek(to: place)
            for _ in 0..<4 { let a = try f.next().map(FilmTests.content), b = try g.next().map(FilmTests.content); #expect(a == b) }
        }
    }
    /// Whatever is wrong with a file, it is refused or shows something, and nothing stops.
    @Test(arguments: ["tone.mp3", "tone.m4a", "tone.flac", "tone-alac.m4a", "tone.caf", "tone.aiff", "tone.ogg", "tone.oga", "tone.opus", "tone.webm", "later-vorbis.mkv", "later-opus.mkv", "high.mp4", "base.264", "pairs.264", "fields.264", "ten.264", "wide.264", "full.264", "exact.264", "main.mp4", "fine.265", "vp8.webm", "vp9.webm", "vp9fine.webm", "av1.webm", "av1fine.mkv", "turned.heic", "clear.avif"])
    func `damaged files do no harm`(_ name: String) async throws {
        let whole = try file(name)
        var x: UInt64 = 0x9E37_79B9_7F4A_7C15
        func random(_ n: Int) -> Int { x ^= x << 13; x ^= x >> 7; x ^= x << 17; return Int(x >> 1) % n }
        for round in 0..<40 {
            var d = whole
            for _ in 0...random(10) { d[round % 3 == 0 ? random(min(400, d.count)) : random(d.count)] = UInt8(random(256)) }
            if round % 4 == 0 { d.removeLast(random(d.count / 2)) }
            if let s = try? SoundFile(d) { _ = s.samples(0..<min(s.count, 20000)); if s.count > 9000 { _ = s.samples(s.count / 2..<s.count / 2 + 3000) } }
            if let m = try? Movie(MediaSource(d), samples: .later) { for t in m.tracks { _ = t.captions(in: d) } }
            if Still.canRead(d.span) { _ = try? Still(d).pixels() } else if var f = try? FilmReader(d) {
                var one: [[Int]] = [], many: [[Int]] = []
                for _ in 0..<70 { if let p = try? f.next() { one.append(FilmTests.content(p)) } }
                f.seek(to: .min)
                try? await f.forEach(workers: 4) { many.append(FilmTests.content($0)); return true }
                #expect(one.isEmpty || f.track == nil || one.suffix(many.count) == many.suffix(one.count))
            }
        }
    }
}
