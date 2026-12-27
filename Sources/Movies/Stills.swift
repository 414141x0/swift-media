// Movies/Stills.swift
// Files of pictures that are coded like films, as cameras of phones write them: HEIF, HEIC and AVIF.

public import MediaBits

/// A picture in such a file, or something that belongs to one.
public struct StillItem: Sendable {
    public var number = 0
    /// How it is coded, such as `hvc1`, or `grid` if it is put together from others.
    public var codec: FourLetters = "none", configuration: [UInt8] = []
    /// Whether it is only a part of others.
    public var isHidden = false
    /// Where its data are, one part after the other.
    public var ranges: [Range<Int>] = []
    /// How large it is before it is turned.
    public var width = 0, height = 0
    /// Which part of that is seen, if not all.
    public var crop: (left: Int, top: Int, width: Int, height: Int)?
    /// How often it is turned to the left by a quarter, and then whether left and right change places, or top and bottom.
    public var quarterTurns = 0, isMirrored = false, isFlipped = false
    /// The numbers for its primary colours, for how they become light, and for how brightness and colour are parted, as the standards have
    /// them. 2 is not known.
    public var colors: (primaries: Int, transfer: Int, matrix: Int, isFull: Bool)?
    /// Its colours as an ICC profile.
    public var profile: [UInt8]?
    /// What it is made from, by row, or whatever else belongs to it: the numbers of other items.
    public var parts: [Int] = [], thumbnails: [Int] = [], extras: [Int] = []
    /// What a picture says that is only an extra for another one, such as for how opaque that is.
    public var purpose = ""
}

public struct StillFile: Sendable {
    public var items: [StillItem] = []
    /// The number of the item that is meant to be seen.
    public var main = 0

    /// Whether data could be such a file, by its first bytes.
    public static func canRead(_ d: borrowing Span<UInt8>) -> Bool {
        guard d.count >= 16, d[4] == 0x66, d[5] == 0x74, d[6] == 0x79, d[7] == 0x70 else { return false }
        let known: [UInt32] = [0x6865_6963, 0x6865_6978, 0x6865_696D, 0x6865_6973, 0x6D69_6631, 0x6176_6966]
        return stride(from: 8, to: min(d.count - 3, 64), by: 4).contains { i in i != 12 && known.contains(UInt32(d[i]) << 24 | UInt32(d[i + 1]) << 16 | UInt32(d[i + 2]) << 8 | UInt32(d[i + 3])) }
    }
    public subscript(_ number: Int) -> StillItem? { items.first { $0.number == number } }

    public init(_ data: borrowing Span<UInt8>) throws(MediaError) {
        let d = data.bytes
        guard let meta = Box.all(d, 0..<d.byteCount)["meta"] else { throw .unsupported }
        let boxes = meta.boxes(d, skip: 4)
        guard let list = boxes["iinf"], let places = boxes["iloc"] else { throw .damaged }
        if let b = boxes["pitm"] { var f = Fields(d, at: b.start); main = f.take(4) >> 24 == 0 ? f.take(2) : f.take(4) }
        for b in list.boxes(d, skip: d.load(fromByteOffset: list.start, as: UInt8.self) == 0 ? 6 : 8) where b.name == "infe" {
            var f = Fields(d, at: b.start), i = StillItem()
            let head = f.take(4)
            guard head >> 24 > 1 else { continue }
            i.isHidden = head & 1 == 1; i.number = head >> 24 == 2 ? f.take(2) : f.take(4)
            f.skip(2); i.codec = f.name()
            items.append(i)
        }
        try readPlaces(d, places, boxes["idat"])
        if let b = boxes["iref"] {
            let isLong = d.load(fromByteOffset: b.start, as: UInt8.self) > 0
            for r in b.boxes(d, skip: 4) {
                var f = Fields(d, at: r.start)
                let from = f.take(isLong ? 4 : 2), n = f.take(2), to = (0..<min(n, (r.end - r.start) / 2)).map { _ in f.take(isLong ? 4 : 2) }
                if r.name == "dimg", let k = index(from) { items[k].parts = to }
                for t in to { if let k = index(t) { if r.name == "thmb" { items[k].thumbnails.append(from) } else if r.name == "auxl" || r.name == "cdsc" { items[k].extras.append(from) } } }
            }
        }
        if let b = boxes["iprp"]?.boxes(d), let all = b["ipco"]?.boxes(d) { for a in b where a.name == "ipma" { readProperties(d, a, all) } }
        guard !items.isEmpty else { throw .damaged }
    }
    private func index(_ number: Int) -> Int? { items.firstIndex { $0.number == number } }

    private mutating func readPlaces(_ d: RawSpan, _ b: Box, _ inner: Box?) throws(MediaError) {
        var f = Fields(d, at: b.start)
        let version = f.take(4) >> 24, sizes = f.take(2), count = f.take(version < 2 ? 2 : 4)
        let offsetSize = sizes >> 12, lengthSize = sizes >> 8 & 15, baseSize = sizes >> 4 & 15, placeSize = version > 0 ? sizes & 15 : 0
        guard max(offsetSize, lengthSize, baseSize, placeSize) <= 8, count <= (b.end - b.start) / 6 else { throw .damaged }
        for _ in 0..<count {
            let k = index(f.take(version < 2 ? 2 : 4)), kind = version > 0 ? f.take(2) & 15 : 0
            f.skip(2)
            let base = f.take(baseSize), n = f.take(2)
            for _ in 0..<n where !f.isShort {
                f.skip(placeSize)
                let from = (kind == 1 ? inner?.start ?? 0 : 0) &+ base &+ f.take(offsetSize), length = f.take(lengthSize)
                guard kind < 2, from >= 0, from <= d.byteCount, length >= 0 else { continue }
                if let k { items[k].ranges.append(from..<min(from + (length == 0 ? d.byteCount : length), d.byteCount)) }
            }
        }
    }
    private mutating func readProperties(_ d: RawSpan, _ b: Box, _ all: [Box]) {
        var f = Fields(d, at: b.start)
        let head = f.take(4), n = f.take(4)
        for _ in 0..<n where !f.isShort {
            let k = index(f.take(head >> 24 == 0 ? 2 : 4))
            for _ in 0..<f.take(1) {
                let p = head & 1 == 1 ? f.take(2) & 0x7FFF : f.take(1) & 0x7F
                if let k, p > 0, p <= all.count { readProperty(d, all[p - 1], &items[k]) }
            }
        }
    }
    private func readProperty(_ d: RawSpan, _ b: Box, _ i: inout StillItem) {
        var f = Fields(d, at: b.start)
        switch b.name {
        case "hvcC", "av1C", "avcC": i.configuration = d.array(b.start..<b.end)
        case "ispe": f.skip(4); i.width = f.take(4); i.height = f.take(4)
        case "clap":
            let v = (0..<8).map { _ in f.signed(4) }
            guard v[1] > 0, v[3] > 0, v[5] > 0, v[7] > 0 else { return }
            // It is told how far the middle of it is from that of all.
            let w = v[0] / v[1], h = v[2] / v[3], x = (i.width - w) / 2 + v[4] / v[5], y = (i.height - h) / 2 + v[6] / v[7]
            if w > 0, h > 0, x >= 0, y >= 0, x + w <= i.width, y + h <= i.height { i.crop = (x, y, w, h) }
        case "irot": i.quarterTurns = f.take(1) & 3
        case "imir": if f.take(1) & 1 == 1 { i.isMirrored.toggle() } else { i.isFlipped.toggle() }
        case "auxC": i.purpose = String(decoding: d.array(b.start + 4..<b.end).prefix { $0 != 0 }, as: UTF8.self)
        case "colr":
            switch f.name() {
            case "nclx": i.colors = (f.take(2), f.take(2), f.take(2), f.take(1) >> 7 == 1)
            case "prof", "rICC": i.profile = d.array(b.start + 4..<b.end)
            default: break
            }
        default: break
        }
    }
}
