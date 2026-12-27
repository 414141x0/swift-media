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

    @Test(arguments: ["tone.wav", "tone.aiff", "tone.flac", "tone-alac.m4a", "tone.caf"]) func `what is exact stays exact`(_ name: String) throws {
        let s = try SoundFile(file(name)).samples()
        #expect(s.rate == 44100 && s.channels == 2)
        #expect(s.values == Self.tone.map { Float($0) / 32768 })
    }
    @Test(arguments: [("tone.mp3", 0.006), ("tone.m4a", 0.006), ("tone.au", 0.006)]) func `what is smaller sounds the same`(_ name: String, _ most: Float) throws {
        let s = try SoundFile(file(name)).samples()
        #expect(s.channels == 2 && s.count >= 12000)
        var error: Float = 0
        for i in 2000..<20000 { error += abs(s.values[i] - Float(Self.tone[i]) / 32768) }
        #expect(error / 18000 < most, "\(name): \(error / 18000)")
    }
    @Test(arguments: ["tone.mp3", "tone.m4a", "tone.flac", "tone-alac.m4a"]) func `any part is like the whole`(_ name: String) async throws {
        let f = try SoundFile(file(name)), all = f.samples(), part = f.samples(5000..<7000)
        #expect(part.values == Array(all.values[10000..<14000]))
        #expect(await f.concurrentSamples() == all)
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
    @Test(arguments: [("high.mp4", 0x3a72_8172_0e71_3a7d), ("base.264", 0xd9c2_2da8_d84c_b089), ("main.mp4", 0xb059_41f0_ee3f_4fd6), ("fine.265", 0x3ac8_bfef_2629_ecc4)] as [(String, UInt64)])
    func `every pixel is right`(_ name: String, _ sum: UInt64) throws {
        let f = try Self.sum(name)
        #expect(f.count == 12)
        #expect(f.sum == sum)
    }
    @Test(arguments: ["high.mp4", "main.mp4"]) func `a film goes on from any time`(_ name: String) throws {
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
    @Test(arguments: ["high.mp4", "base.264", "main.mp4", "fine.265"], [1, 3, 12]) func `many cores make the same as one`(_ name: String, _ workers: Int) async throws {
        var one = try FilmReader(file(name)), many = try FilmReader(file(name)), all: [[Int]] = [], k = 0
        while let p = try one.next() { all.append(Self.content(p)) }
        try await many.forEach(workers: workers) { p in #expect(Self.content(p) == all[k]); k += 1; return true }
        #expect(k == all.count)
    }
    @Test func `whoever stops can go on`() async throws {
        var film = try FilmReader(file("high.mp4")), times: [Int] = [], all: [Int] = []
        try await film.forEach { all.append($0.time); return true }
        film.seek(to: 0)
        while times.count < all.count { let before = times.count; try await film.forEach(workers: 4) { times.append($0.time); return times.count - before < 5 } }
        #expect(times == all)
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

@Suite struct DamageTests {
    /// Whatever is wrong with a file, it is refused or shows something, and nothing stops.
    @Test(arguments: ["tone.mp3", "tone.m4a", "tone.flac", "tone-alac.m4a", "tone.caf", "tone.aiff", "high.mp4", "base.264", "main.mp4", "fine.265", "turned.heic"])
    func `damaged files do no harm`(_ name: String) async throws {
        let whole = try file(name)
        var x: UInt64 = 0x9E37_79B9_7F4A_7C15
        func random(_ n: Int) -> Int { x ^= x << 13; x ^= x >> 7; x ^= x << 17; return Int(x >> 1) % n }
        for round in 0..<40 {
            var d = whole
            for _ in 0...random(10) { d[round % 3 == 0 ? random(min(400, d.count)) : random(d.count)] = UInt8(random(256)) }
            if round % 4 == 0 { d.removeLast(random(d.count / 2)) }
            if let s = try? SoundFile(d) { _ = s.samples(0..<min(s.count, 20000)) }
            if Still.canRead(d.span) { _ = try? Still(d).pixels() } else if var f = try? FilmReader(d) {
                var one: [[Int]] = [], many: [[Int]] = []
                for _ in 0..<40 { if let p = try? f.next() { one.append(FilmTests.content(p)) } }
                f.seek(to: 0)
                try? await f.forEach(workers: 4) { many.append(FilmTests.content($0)); return true }
                #expect(one.isEmpty || f.track == nil || one.suffix(many.count) == many.suffix(one.count))
            }
        }
    }
}
