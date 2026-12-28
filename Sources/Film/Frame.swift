// Film/Frame.swift
// Pictures that others are made from, while they are made themselves.

import Synchronization
import _Concurrency

/// Some rows of a picture. Nothing in it changes any more.
final class Band: Sendable {
    /// All numbers, with eight bits each or with more, as `PictureLayout` says. One of both is empty.
    let bytes: [UInt8], wide: [UInt16]
    /// Where its blocks came from, for those pictures that are made from this one.
    let motion: Motion, settled: [Settled]
    /// The segments of its units, where a film keeps those.
    let marks: [UInt8]
    /// How its blocks moved, and how likely everything was in the end, where a picture is read before it is made.
    let moves: [Travel], odds: [UInt8]
    init(bytes: [UInt8] = [], wide: [UInt16] = [], motion: Motion = Motion(), settled: [Settled] = [], marks: [UInt8] = [], moves: [Travel] = [], odds: [UInt8] = []) {
        self.bytes = bytes; self.wide = wide; self.motion = motion; self.settled = settled; self.marks = marks; self.moves = moves; self.odds = odds
    }
}

/// A picture that others can be made from. It is there from the start, and its bands come one after the other, so several can be made at once.
final class Frame: Sendable {
    private final class Place: Sendable { let band = AtomicLazyReference<Band>() }
    let layout: PictureLayout
    /// Different for each picture of a film.
    let number: Int32
    /// Where it is in the order in which pictures are shown.
    let order: Int
    /// What was read of it, in a single band, where that is done before anything is drawn. Others need that much earlier than the pixels.
    let reading: Frame?
    /// Its two halves, each with every other line, where films have those. Pictures can be made from one of them.
    let halves: [Frame]
    /// Whether it is, or its halves are, a picture of one half that was coded on its own.
    let isHalf: Bool
    private let places: [Place], bell: Bell

    init(_ layout: PictureLayout, number: Int32, order: Int, isRead: Bool = false, halves: [Frame] = [], isHalf: Bool = false) {
        self.layout = layout; self.number = number; self.order = order; self.halves = halves; self.isHalf = isHalf
        reading = isRead ? Frame(PictureLayout(width: 2, height: 2, isWhole: true), number: number, order: order) : nil
        places = (0..<layout.count).map { _ in Place() }; bell = Bell()
    }
    /// One that looks like another.
    init(_ other: Frame, number: Int32, order: Int, halves: [Frame] = []) { self.halves = halves; isHalf = other.isHalf; layout = other.layout; self.number = number; self.order = order; reading = other.reading; places = other.places; bell = other.bell }

    /// How many bands are done, from the first on.
    var count: Int { bell.count.load(ordering: .acquiring) }
    /// The next band. Only who makes the picture calls this, and once for each.
    func add(_ b: Band) { _ = places[count].band.storeIfNil(b); bell.count.add(1, ordering: .sequentiallyConsistent) }
    /// A band that is known to be done.
    @inline(__always) func band(_ k: Int) -> Band {
        guard let b = places[k].band.load() else { preconditionFailure("Nobody waited for this") }
        return b
    }
    /// The band with a row, and where in it the first number of that is.
    func row(_ plane: Int, _ y: Int) -> (Band, Int) {
        let k = min(y << layout.fewer(plane).y / layout.high, layout.count - 1)
        return (band(k), layout.start(plane, k) + y * (plane > 0 ? layout.colorStride : layout.stride))
    }
    /// Waits until a band is done.
    func wait(for band: Int) async { if count <= band { await bell.wait(for: band) } }
    /// Tells whoever waits that there is more.
    func ring() async {
        if let reading { await reading.ring() }
        for h in halves { await h.ring() }
        if bell.isWaitedFor.load(ordering: .sequentiallyConsistent) { await bell.ring() }
    }
}

/// Wakes those who wait for a part of a picture.
private actor Bell {
    nonisolated let count = Atomic(0), isWaitedFor = Atomic(false)
    private var waiting: [(band: Int, who: CheckedContinuation<Void, Never>)] = []

    func wait(for band: Int) async {
        // Whoever adds a band looks at this afterwards, so either they see it, or the band is seen here.
        isWaitedFor.store(true, ordering: .sequentiallyConsistent)
        if count.load(ordering: .sequentiallyConsistent) > band { return }
        await withCheckedContinuation { waiting.append((band, $0)) }
    }
    func ring() {
        let n = count.load(ordering: .sequentiallyConsistent)
        for w in waiting where w.band < n { w.who.resume() }
        waiting.removeAll { $0.band < n }
        // As long as anybody waits this stays true, so that no band is added without a word.
        if waiting.isEmpty { isWaitedFor.store(false, ordering: .sequentiallyConsistent) }
    }
}

/// How far a picture has come.
enum Progress {
    /// Nothing is left to do, or another band is there and others have to be told, or a band of another picture is needed first.
    case done, more, waits(Frame, Int)
}
