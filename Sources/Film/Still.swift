// Film/Still.swift
// Pictures that are coded like a film with only one, often in many parts next to each other. Phones keep their photos like that.

public import MediaBits
public import Movies
import _Concurrency

/// A picture in a HEIC or AVIF file.
public struct Still: Sendable {
    /// How large it is as it is to be seen, once it is turned upright.
    public let width: Int, height: Int
    /// Whether some of it can be seen through.
    public var hasAlpha: Bool { alpha != nil }
    /// The numbers for its colours, and an ICC profile if it has one.
    public let colors: PictureColors, profile: [UInt8]?
    /// What the camera wrote about it, as TIFF data.
    public let details: [UInt8]?

    private let data: [UInt8], main: StillItem, parts: [StillItem], alpha: [StillItem]?, alphaItem: StillItem?

    /// - Parameters:
    ///   - data: The whole file.
    ///   - number: Which of its pictures is wanted, by its number, if not the one that the file means to be seen.
    ///   - isSmall: Whether a small one for lists is enough, if there is one.
    public init(_ data: [UInt8], _ number: Int? = nil, isSmall: Bool = false) throws(MediaError) {
        let file = try StillFile(data.span)
        guard var item = file[number ?? file.main] else { throw .damaged }
        let whole = item
        if isSmall, let t = item.thumbnails.lazy.compactMap({ file[$0] }).first { item = t; item.quarterTurns = whole.quarterTurns; item.isMirrored = whole.isMirrored; item.isFlipped = whole.isFlipped }
        parts = try Self.parts(of: item, file, data)
        guard 1...16384 ~= item.width, 1...16384 ~= item.height else { throw .damaged }
        let extras = item.extras.compactMap { file[$0] }, a = extras.first { $0.purpose.hasSuffix(":alpha") || $0.purpose.hasSuffix(":auxid:1") }
        if let a, a.width == item.width, a.height == item.height { alphaItem = a; alpha = try Self.parts(of: a, file, data) } else { alphaItem = nil; alpha = nil }
        var c = PictureColors()
        if let n = whole.colors ?? parts[0].colors { c.primaries = n.primaries; c.transfer = n.transfer; c.matrix = n.matrix; c.isFull = n.isFull } else { c = try Self.colors(parts[0]) }
        // Without a word about it, they are like those of other photos.
        if c.matrix == 2 { c.matrix = 6 }
        colors = c; profile = whole.profile ?? parts[0].profile
        details = whole.extras.lazy.compactMap { file[$0] }.first { $0.codec == "Exif" }.flatMap { i in
            let all = i.ranges.flatMap { data[$0] }
            guard all.count > 4 else { return nil }
            let skip = 4 + all[0..<4].reduce(0) { $0 << 8 | Int($1) }
            return skip < all.count ? Array(all[skip...]) : nil
        }
        let isTurned = item.quarterTurns & 1 == 1
        let w = item.crop?.width ?? item.width, h = item.crop?.height ?? item.height
        width = isTurned ? h : w; height = isTurned ? w : h
        main = item; self.data = data
    }
    private static func parts(of item: StillItem, _ file: StillFile, _ data: [UInt8]) throws(MediaError) -> [StillItem] {
        if item.codec == "hvc1" || item.codec == "av01" { return [item] }
        guard item.codec == "grid", let r = item.ranges.first, r.count >= 8 else { throw .unsupported }
        let parts = item.parts.compactMap { file[$0] }, down = Int(data[r.lowerBound + 2]) + 1, across = Int(data[r.lowerBound + 3]) + 1
        guard parts.count == across * down, let first = parts.first, first.width > 0, first.height > 0, first.width & 1 == 0, first.height & 1 == 0,
              first.width * across >= item.width, first.height * down >= item.height, first.width * (across - 1) < item.width, first.height * (down - 1) < item.height,
              first.codec == "hvc1" || first.codec == "av01", parts.allSatisfy({ $0.codec == first.codec && $0.width == first.width && $0.height == first.height }) else { throw .damaged }
        return parts
    }
    private static func colors(_ p: StillItem) throws(MediaError) -> PictureColors {
        if p.codec == "hvc1" { return try HEVCDecoder(configuration: p.configuration.span.bytes).colors ?? PictureColors() }
        // The first four bytes say what follows once more.
        var d = AV1Decoder()
        if p.configuration.count > 4 { try d.decode(p.configuration, 4..<p.configuration.count, time: 0) }
        return d.colors ?? PictureColors()
    }

    /// Whether data could be such a picture, by its first bytes.
    public static func canRead(_ data: borrowing Span<UInt8>) -> Bool { StillFile.canRead(data) }

    /// The picture as it is coded, before it is turned.
    public func picture() throws(MediaError) -> Picture { try Self.join((0..<parts.count).map { i throws(MediaError) in try decode(parts[i]) }, main, parts[0], colors) }
    /// The same, made on several cores.
    public func concurrentPicture() async throws(MediaError) -> Picture { try await Self.join(all(parts), main, parts[0], colors) }

    /// All pixels upright, row by row, each as red, green, blue and how opaque it is.
    public func pixels() throws(MediaError) -> [UInt8] {
        var p = try picture().pixels()
        if let alpha { try cover(&p, Self.join(alpha.map { a throws(MediaError) in try decode(a) }, main, alpha[0], colors)) }
        return turned(p)
    }
    /// The same, made on several cores.
    public func concurrentPixels() async throws(MediaError) -> [UInt8] {
        var p = try await concurrentPicture().concurrentPixels()
        if let alpha { try await cover(&p, Self.join(all(alpha), main, alpha[0], colors)) }
        return turned(p)
    }

    private func decode(_ item: StillItem) throws(MediaError) -> Picture {
        var maker = FilmMaker()
        if item.codec == "av01" {
            let all = item.ranges.count == 1 ? data : item.ranges.flatMap { data[$0] }
            var d = AV1Decoder()
            try d.decode(all, item.ranges.count == 1 ? item.ranges[0] : 0..<all.count, time: 0)
            guard let p = d.next() else { throw .damaged }
            while let j = d.nextJob() { maker.make(j) }
            return p
        }
        var d = try HEVCDecoder(configuration: item.configuration.span.bytes)
        if item.ranges.count == 1 { try d.decode(data.span.bytes.extracting(item.ranges[0]), time: 0) } else { let all = item.ranges.flatMap { data[$0] }; try d.decode(all.span.bytes, time: 0) }
        d.end()
        guard let p = d.next() else { throw .damaged }
        while let j = d.nextJob() { maker.make(.hevc(j)) }
        return p
    }
    /// Decodes parts next to each other, as many at once as there are cores.
    private func all(_ parts: [StillItem]) async throws(MediaError) -> [Picture] {
        let made = await withTaskGroup(of: (Int, Result<Picture, MediaError>).self) { group in
            var all = [Result<Picture, MediaError>?](repeating: nil, count: parts.count), next = 0
            func one(_ i: Int) -> Result<Picture, MediaError> { do throws(MediaError) { return .success(try decode(parts[i])) } catch { return .failure(error) } }
            while next < min(parts.count, 16) { let i = next; group.addTask { (i, one(i)) }; next += 1 }
            while let (i, p) = await group.next() {
                all[i] = p
                if next < parts.count { let i = next; group.addTask { (i, one(i)) }; next += 1 }
            }
            return all
        }
        var pictures: [Picture] = []
        for m in made { if let m { pictures.append(try m.get()) } }
        return pictures
    }
    /// Puts parts of the same size together, and takes what is seen of them.
    private static func join(_ all: [Picture], _ item: StillItem, _ part: StillItem, _ colors: PictureColors) throws(MediaError) -> Picture {
        let p = try whole(all, item, part, colors)
        guard let c = item.crop else { return p }
        return Picture(width: c.width, height: c.height, time: 0, colors: colors, bits: p.bits, colorBits: p.colorBits, frame: p.frame, left: p.left + c.left, top: p.top + c.top)
    }
    private static func whole(_ all: [Picture], _ item: StillItem, _ part: StillItem, _ colors: PictureColors) throws(MediaError) -> Picture {
        guard let first = all.first, all.allSatisfy({ $0.width == first.width && $0.height == first.height && $0.bits == first.bits }), first.width * all.count >= item.width, first.height * all.count >= item.height else { throw .damaged }
        if all.count == 1 { return Picture(width: item.width, height: item.height, time: 0, colors: colors, bits: first.bits, colorBits: first.colorBits, frame: first.frame, left: first.left, top: first.top) }
        guard first.width == part.width, first.height == part.height else { throw .damaged }
        let across = (item.width + part.width - 1) / part.width, down = all.count / across
        let layout = PictureLayout(width: across * part.width, height: down * part.height, border: 16, isWhole: true), frame = Frame(layout, number: 0, order: 0)
        var out = [UInt16](repeating: 0, count: layout.size(0))
        for c in 0..<3 {
            let half = c == 0 ? 0 : 1, stride = layout.stride >> half, w = part.width >> half, h = part.height >> half
            for (i, p) in all.enumerated() {
                for y in 0..<h {
                    let (band, from) = p.frame.row(c, p.top >> half + y)
                    WideBlocks.copy(band.wide, from + p.left >> half, 0, &out, layout.start(c, 0) + ((i / across) * h + y) * stride + (i % across) * w, stride, w, 1)
                }
            }
        }
        frame.add(Band(wide: out))
        return Picture(width: item.width, height: item.height, time: 0, colors: colors, bits: first.bits, colorBits: first.colorBits, frame: frame, left: 0, top: 0)
    }
    /// Makes pixels as opaque as the brightness of another picture says.
    private func cover(_ p: inout [UInt8], _ a: Picture) throws(MediaError) {
        let b = a.brightness
        guard b.count * 4 == p.count else { throw .damaged }
        var m = p.mutableSpan
        for i in 0..<b.count { m[i &* 4 &+ 3] = b[i] }
    }
    private func turned(_ p: [UInt8]) -> [UInt8] {
        let turns = main.quarterTurns, isFlipped = main.isFlipped, isMirrored = main.isMirrored
        if turns == 0, !isFlipped, !isMirrored { return p }
        let w = main.crop?.width ?? main.width, h = main.crop?.height ?? main.height, outWidth = width, outHeight = height, s = p.span.bytes
        return [UInt8](capacity: p.count) { out in
            for y in 0..<outHeight {
                for x in 0..<outWidth {
                    let a = isMirrored ? outWidth &- 1 &- x : x, b = isFlipped ? outHeight &- 1 &- y : y
                    let i = switch turns { case 1: a &* w &+ w &- 1 &- b; case 2: (h &- 1 &- b) &* w &+ w &- 1 &- a; case 3: (h &- 1 &- a) &* w &+ b; default: b &* w &+ a }
                    let v = s.load(fromByteOffset: i &* 4, as: SIMD4<UInt8>.self)
                    for k in 0..<4 { out.append(v[k]) }
                }
            }
        }
    }
}
