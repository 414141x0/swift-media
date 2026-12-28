// MediaTests/WritingTests.swift
// Whatever is written must be read as it was.

import Testing
@testable import Film
@testable import MediaBits
import Movies
import SIMDKit
import Sound

struct WritingTests {
    @Test func arithmeticIsReadAsItWasWritten() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            var start = Arithmetic<2048>([])
            for i in 0..<512 { start.states[i] = UInt8.random(in: 0..<124, using: &random) }
            var w = ArithmeticWriter(start), all: [(Int, Int)] = []
            let bias = Int.random(in: 1..<30, using: &random)
            for _ in 0..<Int.random(in: 1..<4000, using: &random) {
                let kind = Int.random(in: 0..<20, using: &random), v = Int.random(in: 0..<bias, using: &random) == 0 ? 1 : 0
                let i = kind == 0 ? -1 : kind == 1 ? -2 : Int.random(in: 0..<460, using: &random)
                all.append((i, i == -2 ? 0 : v))
                if i == -1 { w.even(v) } else if i == -2 { w.end(false) } else { w.bit(i, v) }
            }
            w.end(true)
            var r = Arithmetic<2048>(w.bytes)
            r.states = start.states; r.start(at: 0)
            var firstWrong: Int?
            for (k, (i, v)) in all.enumerated() where firstWrong == nil {
                let found = i == -1 ? r.even() : i == -2 ? (r.isEnd() ? 1 : 0) : r.bit(i)
                if found != v { firstWrong = k }
            }
            #expect(firstWrong == nil && r.isEnd(), "\(firstWrong ?? -1) of \(all.count)")
        }
    }

    /// Something that moves, turns lighter and has colours, noise and sharp edges.
    static func scene(_ w: Int, _ h: Int, _ t: Int) -> [UInt8] {
        var p = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4, a = x + 3 * t, b = y - 2 * t, inBox = (a / 24 + b / 24) & 1 == 0, noise = (x &* 7919 &+ y &* 104_729) >> 3 & 7
                p[i] = UInt8(clamping: (inBox ? 60 : 190) + noise + t); p[i + 1] = UInt8(clamping: 40 + x * 160 / w + noise); p[i + 2] = UInt8(clamping: 220 - y * 160 / h)
            }
        }
        return p
    }
    /// How large errors are, in decibels.
    static func quality(_ a: [UInt8], _ b: [UInt8]) -> Double { let e = zip(a, b).reduce(0.0) { let d = Double($1.0) - Double($1.1); return $0 + d * d }; return 10 * Maths.log2(65025 * Double(a.count) / max(e, 1e-9)) / 3.321928 }

    @Test(arguments: [(160, 96, 1), (130, 70, 4), (18, 2, 2), (320, 240, 8)]) func filmsAreReadAsTheyWereWritten(_ w: Int, _ h: Int, _ workers: Int) async throws {
        var film = FilmWriter(width: w, height: h)
        film.quality = 0.8; film.keyDistance = 7; film.picturesPerSecond = 29.97
        let (track, data) = try await film.write(workers: workers) { $0 < 20 ? FilmPicture(pixels: Self.scene(w, h, $0), width: w, height: h) : nil }
        #expect(track.samples.count == 20 && track.samples.indices.filter { track.samples[$0].isKey } == [0, 7, 14] && abs(track.duration - 20 / 29.97) < 1e-3)
        var movie = MovieWriter()
        movie.titles = [("©nam", "Boxes")]
        movie.add(track, from: data)
        let file = movie.file(), back = try Movie(file.span)
        #expect(back.titles.first?.text == "Boxes" && back.tracks[0].samples.count == 20 && back.tracks[0].size == SIMD2(w, h))
        var reader = try FilmReader(file), n = 0
        while let p = try reader.next() {
            #expect(p.width == w && p.height == h)
            if w > 20 { let q = Self.quality(p.pixels(), Self.scene(w, h, n)); #expect(q > 29, "\(n): \(q)") }
            n += 1
        }
        #expect(n == 20)
    }
    @Test func picturesAreMadeFromThoseOnBothSides() async throws {
        // Something else is shown from the 20th picture on.
        let scenes = (0..<40).map { FilmPicture(pixels: Self.scene($0 < 20 ? 160 : 96, $0 < 20 ? 96 : 160, $0), width: 160, height: 96) }
        var files: [[UInt8]] = []
        for workers in [1, 3, 8] {
            let (track, data) = try await FilmWriter(width: 160, height: 96).write(workers: workers) { $0 < 40 ? scenes[$0] : nil }
            #expect(track.samples.map(\.shown).sorted() == (0..<40).map { $0 * track.samples[0].duration } && track.samples.map(\.shown) != track.samples.map(\.time))
            #expect(track.samples.filter(\.isKey).map(\.shown) == [0, 20 * track.samples[0].duration])
            files.append(data)
        }
        #expect(files[0] == files[1] && files[0] == files[2])
    }
    @Test func filmsKeepToTheirRate() async throws {
        var film = FilmWriter(width: 320, height: 240)
        film.bitsPerSecond = 300_000
        let (_, data) = try await film.write { $0 < 150 ? FilmPicture(pixels: Self.scene(320, 240, $0 / 2), width: 320, height: 240) : nil }
        #expect(150_000..<450_000 ~= data.count * 8 / 5, "\(data.count * 8 / 5)")
    }
    @Test(arguments: ["high.mp4", "main.mp4", "tone.m4a", "tone-alac.m4a", "av1.webm"]) func tracksCanMoveToAnotherFile(_ name: String) throws {
        let old = try file(name), a = try Movie(old.span)
        var w = MovieWriter()
        for t in a.tracks { w.add(t, from: old) }
        let new = w.file(), b = try Movie(new.span)
        #expect(a.tracks.count == b.tracks.count)
        for (s, t) in zip(a.tracks, b.tracks) {
            #expect(s.codec == t.codec && s.configuration == t.configuration && s.size == t.size && s.channels == t.channels && s.rate == t.rate && abs(s.duration - t.duration) < 0.002)
            #expect(s.samples.map { old[$0.offset..<$0.offset + $0.size] } == t.samples.map { new[$0.offset..<$0.offset + $0.size] })
            #expect(s.samples.map { [$0.time, $0.shown, $0.duration, $0.isKey ? 1 : 0] } == t.samples.map { [$0.time, $0.shown, $0.duration, $0.isKey ? 1 : 0] })
        }
    }

    /// Tones that move, noise, and a knock now and then.
    static func music(_ rate: Int, _ channels: Int, _ count: Int) -> Samples {
        var values: [Float] = [], noise: UInt32 = 1
        for i in 0..<count {
            let t = Double(i) / Double(rate), knock = i % 9000 < 400 ? 0.4 * exponential(-Double(i % 9000) / 60) : 0
            for c in 0..<channels {
                noise = noise &* 1_664_525 &+ 1_013_904_223
                let tone = sineAndCosine(2 * .pi * (220 + 110 * Double(c)) * t * (1 + 0.1 * t)).sine * 0.3 + sineAndCosine(2 * .pi * 1870 * t).cosine * 0.1
                values.append(Float(tone + (0.01 + knock) * (Double(noise >> 8) / 8_388_608 - 1)))
            }
        }
        return Samples(rate: rate, channels: channels, values: values)
    }
    @Test(arguments: [(1, 0), (1, 1), (2, 5000), (2, 16 * 4096), (6, 700_001 % 9973)]) func flacLosesNothing(_ channels: Int, _ count: Int) async throws {
        for depth in [Samples.FLACDepth.int16, .int24] {
            var s = Self.music(44100, channels, count)
            let scale: Float = depth == .int16 ? 32768 : 8_388_608
            // The loudest and the quietest, and a stretch of silence.
            for i in s.values.indices { s.values[i] = (s.values[i] * scale).rounded() / scale; if i / 4096 == 2 { s.values[i] = 0 }; if i / 256 == 5 { s.values[i] = i & 1 == 0 ? -1 : 1 - 1 / scale } }
            let d = s.flac(depth), other = await s.concurrentFLAC(depth)
            #expect(d == other)
            if count == 0 { continue }
            #expect(try SoundFile(d).samples() == s)
            let track = await s.track(.flac(depth))
            var movie = MovieWriter()
            movie.add(track.track, from: track.data)
            #expect(try SoundFile(movie.file()).samples() == s)
        }
    }
    @Test(arguments: [(44100, 2, 128_000, 14.0), (48000, 1, 96_000, 17), (22050, 2, 64_000, 13), (8000, 1, 24_000, 11), (48000, 6, 384_000, 14)])
    func aacIsHeardAsItWas(_ rate: Int, _ channels: Int, _ bits: Int, _ least: Double) async throws {
        let s = Self.music(rate, channels, rate * 4 + 77), d = await s.m4a(.aac(bitsPerSecond: bits)), back = try SoundFile(d).samples()
        #expect(back.rate == rate && back.channels == channels && back.count == s.count)
        let made = Double(d.count * 8) / s.duration
        // The file says something about each frame, too.
        #expect(made < Double(bits) * 1.02 + 4500, "\(made)")
        for c in 0..<min(channels, 5) where c != 3 {
            var e = 0.0, a = 0.0
            for i in stride(from: c, to: s.values.count, by: channels) { let v = Double(s.values[i]), d = v - Double(back.values[i]); e += d * d; a += v * v }
            let q = 10 * Maths.log2(a / e) / 3.321928
            #expect(q > least, "\(c): \(q)")
        }
    }
    @Test func silenceIsSmall() async throws {
        let s = Samples(rate: 48000, channels: 2, values: [Float](repeating: 0, count: 96000)), d = await s.m4a()
        #expect(d.count < 2500 && s.flac().count < 500)
        #expect(try SoundFile(d).samples() == s)
        let nothing = await Samples(rate: 48000, channels: 1).m4a()
        #expect(try SoundFile(nothing).count == 0)
    }
}
