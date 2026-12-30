// Movies/Captions.swift
// What is said in a film, to be read.

internal import MediaBits

/// Something to be read for a while.
public struct Caption: Sendable, Equatable {
    /// When it is seen, in seconds.
    public var start: Double, end: Double
    public var text: String
    public init(start: Double, end: Double, text: String) { self.start = start; self.end = end; self.text = text }
}

extension MovieTrack {
    /// Whether ``captions(in:)`` can read it.
    public var hasCaptions: Bool { kind == .text && ["tx3g", "text", "wvtt", "utf8"].contains(codec) }
    /// All that the track says.
    public func captions(in data: [UInt8]) -> [Caption] { captions(in: MediaSource(data)) }
    /// All that the track says, of which each is read on its own.
    public func captions(in source: MediaSource) -> [Caption] {
        guard hasCaptions, scale > 0 else { return [] }
        var w = MediaWindow(source, size: 512)
        return withSamples(in: source).samples.compactMap { s in
            guard s.offset >= 0, s.size >= (codec == "utf8" ? 1 : 2), s.offset <= source.count - s.size else { return nil }
            let (bytes, r) = w.take(s.offset..<s.offset + s.size), d = bytes.span.bytes
            if r.count < s.size { return nil }
            var text: String
            if codec == "wvtt" {
                let all = Box.all(d, r).filter { $0.name == "vttc" }
                text = all.compactMap { c in c.boxes(d)["payl"].map { Caption.plain(String(decoding: d.array($0.start..<$0.end), as: UTF8.self)) } }.joined(separator: "\n")
            } else if codec == "utf8" {
                text = Caption.plain(String(decoding: d.array(r), as: UTF8.self))
            } else {
                var f = Fields(d, at: r.lowerBound)
                let n = min(f.take(2), s.size - 2), b = d.array(f.position..<f.position + n)
                text = b.starts(with: [0xFE, 0xFF]) ? String(decoding: stride(from: 2, to: n - 1, by: 2).map { UInt16(b[$0]) << 8 | UInt16(b[$0 + 1]) }, as: UTF16.self) : String(decoding: b, as: UTF8.self)
            }
            if text.isEmpty { return nil }
            let t = Double(s.shown - start) / Double(scale) + delay
            return Caption(start: t, end: t + Double(s.duration) / Double(scale), text: text)
        }
    }
}

extension Caption {
    /// Reads a file of its own with captions: SRT or WebVTT.
    public static func all(in file: String) -> [Caption] {
        var all: [Caption] = []
        // Paragraphs, of which each has a line with an arrow, and texts after it.
        var time: (Double, Double)?, lines: [String] = []
        func end() { if let t = time, !lines.isEmpty, t.1 > t.0 { all.append(Caption(start: t.0, end: t.1, text: plain(lines.joined(separator: "\n")))) }; time = nil; lines = [] }
        for l in file.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
            if l.allSatisfy({ $0 == " " || $0 == "\t" }) { end(); continue }
            let words = l.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if time == nil, let i = words.firstIndex(where: { $0 == "-->" }), i > 0, i + 1 < words.count, let a = seconds(words[i - 1]), let b = seconds(words[i + 1]) { time = (a, b) } else if time != nil { lines.append(String(l)) }
        }
        end()
        return all.sorted { $0.start < $1.start }
    }
    /// 01:02:03,450 or 02:03.45
    private static func seconds(_ s: Substring) -> Double? {
        var v = 0.0
        for p in s.split(separator: ":", omittingEmptySubsequences: false) {
            var whole = 0.0, part = 0.0
            for c in p.utf8 {
                if c == 44 || c == 46 { if part > 0 { return nil }; part = 1; continue }
                guard 48...57 ~= c else { return nil }
                if part > 0 { part /= 10; whole += Double(c - 48) * part } else { whole = whole * 10 + Double(c - 48) }
            }
            v = v * 60 + whole
        }
        return v
    }
    /// Without tags, and with what stands for a letter that can't be written.
    static func plain(_ s: String) -> String {
        var out: [UInt8] = [], isTag = false, name: [UInt8]?
        for c in s.utf8 {
            if isTag { if c == 62 { isTag = false }; continue }
            if var n = name {
                if c != 59, n.count < 6 { n.append(c); name = n; continue }
                name = nil
                switch String(decoding: n, as: UTF8.self) { case "amp": out.append(38); case "lt": out.append(60); case "gt": out.append(62); case "nbsp": out += [0xC2, 0xA0]; case "lrm", "rlm": break; case let o: out.append(38); out += o.utf8; out.append(c) }
                continue
            }
            if c == 60 { isTag = true } else if c == 38 { name = [] } else { out.append(c) }
        }
        if let name { out.append(38); out += name }
        return String(decoding: out, as: UTF8.self)
    }
}
