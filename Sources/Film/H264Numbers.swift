// Film/H264Numbers.swift
// Films of H.264 have numbers with eight bits, or with up to 14. Both are read the same way. What is done with many at once is here.

import SIMDKit

// What the standard library asks for wherever the lanes of a vector are any kind of number. Without its coders there is less of it.
#if hasFeature(Embedded)
protocol Lane: SIMDScalar, Hashable {}
#else
protocol Lane: SIMDScalar, Hashable, Codable {}
#endif

/// A number of a picture. `UInt8` does all of this with twice as many at once as `UInt16`.
protocol H264Number: FixedWidthInteger, UnsignedInteger, Lane, FullyInhabited, Sendable {
    /// What is added to pixels, and the frequencies that it is made from.
    associatedtype Wave: FixedWidthInteger, SignedInteger, BitwiseCopyable, Sendable
    /// Rows of up to 16 pixels, as they are guessed.
    typealias Rows = InlineArray<16, SIMD16<Self>>
    typealias Waves = InlineArray<1024, Wave>

    /// The numbers that a band has, and a band that has them.
    static func numbers(_ b: Band) -> [Self]
    static func band(_ all: [Self], _ motion: Motion) -> Band

    static func load4(_ d: borrowing RawSpan, _ i: Int) -> SIMD4<Int32>
    static func load8(_ d: borrowing RawSpan, _ i: Int) -> SIMD8<Self>
    static func load16(_ d: borrowing RawSpan, _ i: Int) -> SIMD16<Self>
    static func store4(_ v: SIMD4<Int32>, _ d: inout MutableRawSpan, _ i: Int)
    static func store8(_ v: SIMD8<Self>, _ d: inout MutableRawSpan, _ i: Int)
    static func store16(_ v: SIMD16<Self>, _ d: inout MutableRawSpan, _ i: Int)

    /// Brightness from between the pixels at `at`, by quarters of a pixel, and colour, by eighths.
    static func bright(_ d: RawSpan, _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ h: Int, _ bits: Int, _ out: inout Rows)
    static func color(_ d: RawSpan, _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ h: Int, _ bits: Int, _ out: inout Rows)
    static func weigh(_ a: inout Rows, _ h: Int, _ w: Weight, _ shift: Int, _ bits: Int)
    static func weigh(_ a: inout Rows, _ b: inout Rows, _ h: Int, _ w: Weight, _ x: Weight, _ shift: Int, _ bits: Int)
    static func mix(_ a: inout Rows, _ b: inout Rows, _ h: Int)
    /// Writes the first `w` pixels of each row, which are 2, 4, 8 or 16.
    static func store(_ a: inout Rows, _ p: inout [Self], _ at: Int, _ stride: Int, _ w: Int, _ h: Int)
    /// Adds 8 by 8 frequencies to pixels, and forgets them.
    static func add8(_ c: inout Waves, _ from: Int, _ p: inout [Self], _ at: Int, _ stride: Int, _ bits: Int)

    /// The same numbers with a sign, and back again: only their lower halves, or none that are outside of what `bits` allow.
    static func wide<L: H264Lane>(_ v: SIMD16<Self>, _ l: L.Type) -> SIMD16<L>
    static func low<L: H264Lane>(_ v: SIMD16<L>) -> SIMD16<Self>
    static func narrow<L: H264Lane>(_ v: SIMD16<L>, _ bits: Int) -> SIMD16<Self>
    /// Smooths an edge, or all that go down in a block.
    static func smooth(_ p: inout [Self], _ at: Int, _ stride: Int, isDown: Bool, _ e: Blocks.Edge4, _ isColor: Bool, _ count: Int, _ bits: Int)
    static func smoothDown(_ p: inout [Self], _ at: Int, _ stride: Int, _ edges: inout InlineArray<4, Blocks.Edge4>, _ bits: Int)
}

/// What edges are smoothed with: 16 bits, or 32 for the finest films.
protocol H264Lane: FixedWidthInteger, SignedInteger, Lane {
    static func wide(_ v: SIMD16<UInt8>) -> SIMD16<Self>
    static func wide(_ v: SIMD16<UInt16>) -> SIMD16<Self>
    static func wide(_ v: SIMD16<Int16>) -> SIMD16<Self>
    static func low(_ v: SIMD16<Self>) -> SIMD16<UInt8>
    static func low(_ v: SIMD16<Self>) -> SIMD16<UInt16>
    static func narrow(_ v: SIMD16<Self>) -> SIMD16<UInt8>
    static func distance(_ a: SIMD16<Self>, _ b: SIMD16<Self>) -> SIMD16<Self>
    /// No number less than the first or more than the second.
    static func limit(_ v: SIMD16<Self>, _ a: SIMD16<Self>, _ b: SIMD16<Self>) -> SIMD16<Self>
}
extension Int16: H264Lane {
    typealias W = SIMD16<Int16>
    @inline(__always) static func wide(_ v: SIMD16<UInt8>) -> W { Blocks.wide(v) }
    @inline(__always) static func wide(_ v: SIMD16<UInt16>) -> W { W(truncatingIfNeeded: v) }
    @inline(__always) static func wide(_ v: W) -> W { v }
    @inline(__always) static func low(_ v: W) -> SIMD16<UInt8> { Blocks.low(v) }
    @inline(__always) static func low(_ v: W) -> SIMD16<UInt16> { SIMD16<UInt16>(truncatingIfNeeded: v) }
    @inline(__always) static func narrow(_ v: W) -> SIMD16<UInt8> { Blocks.narrow(v) }
    @inline(__always) static func distance(_ a: W, _ b: W) -> W { W(lowHalf: a.lowHalf.distance(to: b.lowHalf), highHalf: a.highHalf.distance(to: b.highHalf)) }
    @inline(__always) static func limit(_ v: W, _ a: W, _ b: W) -> W { v.lesser(b).greater(a) }
}
extension Int32: H264Lane {
    typealias W = SIMD16<Int32>
    @inline(__always) static func wide(_ v: SIMD16<UInt8>) -> W { W(truncatingIfNeeded: v) }
    @inline(__always) static func wide(_ v: SIMD16<UInt16>) -> W { W(truncatingIfNeeded: v) }
    @inline(__always) static func wide(_ v: SIMD16<Int16>) -> W { W(truncatingIfNeeded: v) }
    @inline(__always) static func low(_ v: W) -> SIMD16<UInt8> { SIMD16<UInt8>(truncatingIfNeeded: v) }
    @inline(__always) static func low(_ v: W) -> SIMD16<UInt16> { SIMD16<UInt16>(truncatingIfNeeded: v) }
    @inline(__always) static func narrow(_ v: W) -> SIMD16<UInt8> { low(limit(v, .zero, W(repeating: 255))) }
    @inline(__always) static func distance(_ a: W, _ b: W) -> W { let d = a &- b, s = d &>> 31; return (d ^ s) &- s }
    @inline(__always) static func limit(_ v: W, _ a: W, _ b: W) -> W { v.lesser(b).greater(a) }
}

extension UInt8: H264Number {
    typealias Wave = Int16
    typealias Rows = InlineArray<16, SIMD16<UInt8>>
    typealias Waves = InlineArray<1024, Int16>
    @inline(__always) static func numbers(_ b: Band) -> [UInt8] { b.bytes }
    static func band(_ all: [UInt8], _ motion: Motion) -> Band { Band(bytes: all, motion: motion) }

    @inline(__always) static func load4(_ d: borrowing RawSpan, _ i: Int) -> SIMD4<Int32> { SIMD4(truncatingIfNeeded: d.load(fromByteOffset: i, as: SIMD4<UInt8>.self)) }
    @inline(__always) static func load8(_ d: borrowing RawSpan, _ i: Int) -> SIMD8<UInt8> { d.load(fromByteOffset: i, as: SIMD8<UInt8>.self) }
    @inline(__always) static func load16(_ d: borrowing RawSpan, _ i: Int) -> SIMD16<UInt8> { d.load(fromByteOffset: i, as: SIMD16<UInt8>.self) }
    @inline(__always) static func store4(_ v: SIMD4<Int32>, _ d: inout MutableRawSpan, _ i: Int) { d.storeBytes(of: SIMD4(truncatingIfNeeded: v), toByteOffset: i, as: SIMD4<UInt8>.self) }
    @inline(__always) static func store8(_ v: SIMD8<UInt8>, _ d: inout MutableRawSpan, _ i: Int) { d.storeBytes(of: v, toByteOffset: i, as: SIMD8<UInt8>.self) }
    @inline(__always) static func store16(_ v: SIMD16<UInt8>, _ d: inout MutableRawSpan, _ i: Int) { d.storeBytes(of: v, toByteOffset: i, as: SIMD16<UInt8>.self) }

    @inline(__always) static func bright(_ d: RawSpan, _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ h: Int, _ bits: Int, _ out: inout Rows) { Blocks.bright(d, at, stride, fx, fy, h, &out) }
    @inline(__always) static func color(_ d: RawSpan, _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ h: Int, _ bits: Int, _ out: inout Rows) { Blocks.color(d, at, stride, fx, fy, h, &out) }
    @inline(__always) static func weigh(_ a: inout Rows, _ h: Int, _ w: Weight, _ shift: Int, _ bits: Int) { Blocks.weigh(&a, h, w, shift) }
    @inline(__always) static func weigh(_ a: inout Rows, _ b: inout Rows, _ h: Int, _ w: Weight, _ x: Weight, _ shift: Int, _ bits: Int) { Blocks.weigh(&a, &b, h, w, x, shift) }
    @inline(__always) static func mix(_ a: inout Rows, _ b: inout Rows, _ h: Int) { Blocks.mix(&a, &b, h) }
    @inline(__always) static func store(_ a: inout Rows, _ p: inout [UInt8], _ at: Int, _ stride: Int, _ w: Int, _ h: Int) { Blocks.store(&a, &p, at, stride, w, h) }
    @inline(__always) static func add8(_ c: inout Waves, _ from: Int, _ p: inout [UInt8], _ at: Int, _ stride: Int, _ bits: Int) { Blocks.add8(&c, from, &p, at, stride) }

    @inline(__always) static func wide<L: H264Lane>(_ v: SIMD16<UInt8>, _ l: L.Type) -> SIMD16<L> { L.wide(v) }
    @inline(__always) static func low<L: H264Lane>(_ v: SIMD16<L>) -> SIMD16<UInt8> { L.low(v) }
    @inline(__always) static func narrow<L: H264Lane>(_ v: SIMD16<L>, _ bits: Int) -> SIMD16<UInt8> { L.narrow(v) }
    @inline(__always) static func smooth(_ p: inout [UInt8], _ at: Int, _ stride: Int, isDown: Bool, _ e: Blocks.Edge4, _ isColor: Bool, _ count: Int, _ bits: Int) { Blocks.smooth(&p, at, stride, isDown: isDown, e, isColor, count, 8, Int16.self) }
    @inline(__always) static func smoothDown(_ p: inout [UInt8], _ at: Int, _ stride: Int, _ edges: inout InlineArray<4, Blocks.Edge4>, _ bits: Int) { Blocks.smoothDown(&p, at, stride, &edges) }
}

extension UInt16: H264Number {
    typealias Wave = Int32
    typealias Rows = InlineArray<16, SIMD16<UInt16>>
    typealias Waves = InlineArray<1024, Int32>
    private typealias U = SIMD16<UInt16>
    private typealias I = SIMD16<Int32>
    @inline(__always) static func numbers(_ b: Band) -> [UInt16] { b.wide }
    static func band(_ all: [UInt16], _ motion: Motion) -> Band { Band(wide: all, motion: motion) }

    @inline(__always) static func load4(_ d: borrowing RawSpan, _ i: Int) -> SIMD4<Int32> { SIMD4(truncatingIfNeeded: d.load(fromByteOffset: i &* 2, as: SIMD4<UInt16>.self)) }
    @inline(__always) static func load8(_ d: borrowing RawSpan, _ i: Int) -> SIMD8<UInt16> { d.load(fromByteOffset: i &* 2, as: SIMD8<UInt16>.self) }
    @inline(__always) static func load16(_ d: borrowing RawSpan, _ i: Int) -> SIMD16<UInt16> { d.load(fromByteOffset: i &* 2, as: SIMD16<UInt16>.self) }
    @inline(__always) static func store4(_ v: SIMD4<Int32>, _ d: inout MutableRawSpan, _ i: Int) { d.storeBytes(of: SIMD4(truncatingIfNeeded: v), toByteOffset: i &* 2, as: SIMD4<UInt16>.self) }
    @inline(__always) static func store8(_ v: SIMD8<UInt16>, _ d: inout MutableRawSpan, _ i: Int) { d.storeBytes(of: v, toByteOffset: i &* 2, as: SIMD8<UInt16>.self) }
    @inline(__always) static func store16(_ v: SIMD16<UInt16>, _ d: inout MutableRawSpan, _ i: Int) { d.storeBytes(of: v, toByteOffset: i &* 2, as: SIMD16<UInt16>.self) }

    // MARK: - From other pictures

    @inline(__always) private static func average(_ a: U, _ b: U) -> U { (a | b) &- ((a ^ b) &>> 1) }

    static func bright(_ d: RawSpan, _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ h: Int, _ bits: Int, _ out: inout Rows) {
        if fx | fy == 0 { for r in 0..<h { out[r & 15] = load16(d, at &+ r &* stride) }; return }
        if bits <= 10 { between(d, at, stride, fx, fy, h, bits, &out, Int16.self) } else { between(d, at, stride, fx, fy, h, bits, &out, Int32.self) }
    }
    /// All but whole steps. Half of what is white is taken away from the pixels first, so that 16 bits are enough for ten.
    @inline(__always) private static func between<L: H264Lane>(_ d: RawSpan, _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ h: Int, _ bits: Int, _ out: inout Rows, _ l: L.Type) {
        typealias W = SIMD16<L>
        let half = L(truncatingIfNeeded: 1 << (bits - 1)), top = W(repeating: half &- 1), bottom = W(repeating: 0 &- half)
        @inline(__always) func load(_ i: Int) -> W { L.wide(load16(d, i)) &- half }
        @inline(__always) func six(_ i: Int, _ step: Int) -> W { load(i &- 2 &* step) &+ load(i &+ 3 &* step) &+ (load(i) &+ load(i &+ step)) &* 20 &- (load(i &- step) &+ load(i &+ 2 &* step)) &* 5 }
        @inline(__always) func rounded(_ v: W) -> U { L.low(L.limit((v &+ 16) &>> 5, bottom, top) &+ half) }
        @inline(__always) func whole(_ i: Int) -> U { load16(d, i) }
        if fy == 0 { for r in 0..<h { let i = at &+ r &* stride, m = rounded(six(i, 1)); out[r & 15] = fx == 2 ? m : average(m, whole(fx == 1 ? i : i &+ 1)) }; return }
        if fx == 0 { for r in 0..<h { let i = at &+ r &* stride, m = rounded(six(i, stride)); out[r & 15] = fy == 2 ? m : average(m, whole(fy == 1 ? i : i &+ stride)) }; return }
        if fx & 1 == 1, fy & 1 == 1 {
            for r in 0..<h { let i = at &+ r &* stride; out[r & 15] = average(rounded(six(fy == 1 ? i : i &+ stride, 1)), rounded(six(fx == 1 ? i : i &+ 1, stride))) }
            return
        }
        // The middle of four pixels: first across, then down.
        var rows = InlineArray<32, W>(repeating: .zero)
        for r in 0..<h &+ 5 { rows[r & 31] = six(at &+ (r &- 2) &* stride, 1) }
        let most = I(repeating: 1 << Int32(bits) - 1), middle = Int32(1 << (bits - 1))
        @inline(__always) func pair(_ r: Int, _ s: Int) -> I { I(truncatingIfNeeded: rows[r & 31]) &+ I(truncatingIfNeeded: rows[s & 31]) }
        for r in 0..<h {
            let v = pair(r, r &+ 5) &+ pair(r &+ 2, r &+ 3) &* 20 &- pair(r &+ 1, r &+ 4) &* 5, m = U(truncatingIfNeeded: Int32.limit((v &+ 512) &>> 10 &+ middle, .zero, most))
            if fx == 2 { out[r & 15] = fy == 2 ? m : average(m, rounded(rows[(r &+ (fy == 1 ? 2 : 3)) & 31])) }
            else { out[r & 15] = average(m, rounded(six(at &+ r &* stride &+ (fx == 1 ? 0 : 1), stride))) }
        }
    }
    static func color(_ d: RawSpan, _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ h: Int, _ bits: Int, _ out: inout Rows) {
        if fx | fy == 0 { for r in 0..<h { out[r & 15] = load16(d, at &+ r &* stride) }; return }
        // 64 times ten bits are just as many as there is room for.
        if bits <= 10 {
            let right = UInt16(fx), left = 8 &- right, below = UInt16(fy), above = 8 &- below
            @inline(__always) func across(_ i: Int) -> SIMD8<UInt16> { load8(d, i) &* left &+ load8(d, i &+ 1) &* right }
            var last = across(at)
            for r in 0..<h { let next = across(at &+ (r &+ 1) &* stride); out[r & 15] = U(lowHalf: (last &* above &+ next &* below &+ 32) &>> 6, highHalf: .zero); last = next }
            return
        }
        typealias Q = SIMD8<UInt32>
        let right = UInt32(fx), left = 8 &- right, below = UInt32(fy), above = 8 &- below
        @inline(__always) func across(_ i: Int) -> Q { Q(truncatingIfNeeded: load8(d, i)) &* left &+ Q(truncatingIfNeeded: load8(d, i &+ 1)) &* right }
        for r in 0..<h { let i = at &+ r &* stride; out[r & 15] = U(lowHalf: SIMD8(truncatingIfNeeded: (across(i) &* above &+ across(i &+ stride) &* below &+ 32) &>> 6), highHalf: .zero) }
    }
    @inline(__always) private static func fit(_ v: I, _ bits: Int) -> U { U(truncatingIfNeeded: Int32.limit(v, .zero, I(repeating: 1 << Int32(bits) - 1))) }
    static func weigh(_ a: inout Rows, _ h: Int, _ w: Weight, _ shift: Int, _ bits: Int) {
        let half: Int32 = shift > 0 ? 1 << Int32(shift - 1) : 0, o = w.offset << Int32(bits - 8)
        for r in 0..<h { a[r & 15] = fit((I(truncatingIfNeeded: a[r & 15]) &* w.factor &+ half) &>> Int32(shift) &+ o, bits) }
    }
    static func weigh(_ a: inout Rows, _ b: inout Rows, _ h: Int, _ w: Weight, _ x: Weight, _ shift: Int, _ bits: Int) {
        let half = Int32(1) << Int32(shift), o = ((w.offset + x.offset) << Int32(bits - 8) + 1) >> 1
        for r in 0..<h { a[r & 15] = fit((I(truncatingIfNeeded: a[r & 15]) &* w.factor &+ I(truncatingIfNeeded: b[r & 15]) &* x.factor &+ half) &>> Int32(shift + 1) &+ o, bits) }
    }
    static func mix(_ a: inout Rows, _ b: inout Rows, _ h: Int) { for r in 0..<h { a[r & 15] = average(a[r & 15], b[r & 15]) } }
    static func store(_ a: inout Rows, _ p: inout [UInt16], _ at: Int, _ stride: Int, _ w: Int, _ h: Int) {
        var m = p.mutableSpan
        var d = m.mutableBytes
        switch w {
        case 16: for r in 0..<h { store16(a[r & 15], &d, at &+ r &* stride) }
        case 8: for r in 0..<h { store8(a[r & 15].lowHalf, &d, at &+ r &* stride) }
        case 4: for r in 0..<h { d.storeBytes(of: a[r & 15].lowHalf.lowHalf, toByteOffset: (at &+ r &* stride) &* 2, as: SIMD4<UInt16>.self) }
        default: for r in 0..<h { d.storeBytes(of: a[r & 15].lowHalf.lowHalf.lowHalf, toByteOffset: (at &+ r &* stride) &* 2, as: SIMD2<UInt16>.self) }
        }
    }

    // MARK: - What is added

    static func add8(_ c: inout Waves, _ from: Int, _ p: inout [UInt16], _ at: Int, _ stride: Int, _ bits: Int) {
        typealias E = SIMD8<Int32>
        var m = p.mutableSpan
        var d = m.mutableBytes, s = InlineArray<8, E>(repeating: .zero)
        for r in 0..<8 { for i in 0..<8 { let k = (from &+ r &* 8 &+ i) & 1023; s[r & 7][i] = c[k]; c[k] = 0 } }
        Blocks.turn8(&s); Blocks.step8(&s); Blocks.turn8(&s); Blocks.step8(&s)
        let most = E(repeating: 1 << Int32(bits) - 1)
        for r in 0..<8 { let i = at &+ r &* stride; store8(SIMD8(truncatingIfNeeded: (E(truncatingIfNeeded: load8(d.bytes, i)) &+ (s[r & 7] &+ 32) &>> 6).lesser(most).greater(.zero)), &d, i) }
    }

    // MARK: - Edges

    @inline(__always) static func wide<L: H264Lane>(_ v: SIMD16<UInt16>, _ l: L.Type) -> SIMD16<L> { L.wide(v) }
    @inline(__always) static func low<L: H264Lane>(_ v: SIMD16<L>) -> SIMD16<UInt16> { L.low(v) }
    @inline(__always) static func narrow<L: H264Lane>(_ v: SIMD16<L>, _ bits: Int) -> SIMD16<UInt16> { L.low(L.limit(v, .zero, SIMD16(repeating: L(truncatingIfNeeded: 1 << bits - 1)))) }
    static func smooth(_ p: inout [UInt16], _ at: Int, _ stride: Int, isDown: Bool, _ e: Blocks.Edge4, _ isColor: Bool, _ count: Int, _ bits: Int) {
        // Eight times twelve bits still have room.
        if bits <= 12 { Blocks.smooth(&p, at, stride, isDown: isDown, e, isColor, count, bits, Int16.self) } else { Blocks.smooth(&p, at, stride, isDown: isDown, e, isColor, count, bits, Int32.self) }
    }
    static func smoothDown(_ p: inout [UInt16], _ at: Int, _ stride: Int, _ edges: inout InlineArray<4, Blocks.Edge4>, _ bits: Int) {
        for e in 0..<4 where edges[e].isOn { smooth(&p, at &+ 4 &* e, stride, isDown: true, edges[e], false, 16, bits) }
    }
}
