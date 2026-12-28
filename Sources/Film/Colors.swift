// Film/Colors.swift
// Makes red, green and blue from brightness and two numbers for colour.

import Parallel
import _Concurrency

extension PictureColors {
    /// How much red and blue there are in brightness. If nobody says so, films in high definition have those of its standard.
    fileprivate func weights(isLarge: Bool) -> (red: Double, blue: Double) {
        switch matrix { case 1: (0.2126, 0.0722); case 9, 10: (0.2627, 0.0593); case 4: (0.3, 0.11); case 7: (0.212, 0.087); case 2 where isLarge: (0.2126, 0.0722); default: (0.299, 0.114) }
    }
}
extension Picture {
    /// How brightness and both numbers for colour, as they are kept, become red, green and blue from 0 to 1: three rows, to be multiplied
    /// with the three numbers and 1. It is what a shader needs.
    public var mix: (red: SIMD4<Float>, green: SIMD4<Float>, blue: SIMD4<Float>) {
        let (r, b) = colors.weights(isLarge: height >= 720), g = 1 - r - b, most = Double(1 << bits - 1), step = Double(1 << (bits - 8)), fine = Double(1 << (colorBits - 8))
        let y = colors.isFull ? 1 / most : 1 / (219 * step), k = colors.isFull ? 1 / Double(1 << colorBits - 1) : 1 / (224 * fine), middle = 128 * fine, black = colors.isFull ? 0 : -16 * step * y
        if colors.matrix == 0 {
            let y = Float(y), b = Float(black)
            return (SIMD4(0, 0, y, b), SIMD4(y, 0, 0, b), SIMD4(0, y, 0, b))
        }
        func row(_ blue: Double, _ red: Double) -> SIMD4<Float> { SIMD4(Float(y), Float(blue * k), Float(red * k), Float(black - (blue + red) * k * middle)) }
        return (row(0, 2 * (1 - r)), row(-2 * (1 - b) * b / g, -2 * (1 - r) * r / g), row(2 * (1 - b), 0))
    }

    /// All pixels, row by row, each as red, green, blue and 255, in the colours that the film has.
    public func pixels() -> [UInt8] {
        var all = [UInt8](repeating: 0, count: width * height * 4), out = all.mutableSpan
        fill(0..<height, &out)
        return all
    }
    /// The same, made on several cores.
    public func concurrentPixels() async -> [UInt8] {
        var all = [UInt8](repeating: 0, count: width * height * 4), out = all.mutableSpan
        // As many rows as a band has. If several cores read the same one, they wait for each other whenever they count who holds it.
        let row = width * 4
        if row > 0 { await out.concurrentForEach(partsOf: 64 * row) { place, part in fill(place.lowerBound / row..<place.upperBound / row, &part) } }
        return all
    }

    /// How much of both colours goes into red, green and blue, in 2048ths, and how much brighter a bit of brightness is.
    private struct Mix {
        var bright: Int32, red: Int32, greenBlue: Int32, greenRed: Int32, blue: Int32, black: Int32
        /// The same as `bright` for films that have red, green and blue themselves, in place of the colours.
        var plain: Int32
        /// - Parameters:
        ///   - bits: How fine the numbers are. Colours come eight times as large as they are.
        ///   - fine: The same for colours.
        init(_ c: PictureColors, _ bits: Int, _ fine: Int, isLarge: Bool) {
            let (r, b) = c.weights(isLarge: isLarge)
            let most = Double(1 << bits - 1), step = Double(1 << (bits - 8)), y = c.isFull ? 255 / most : 255 / (219 * step), k = c.isFull ? 255 / Double(1 << fine - 1) : 255 / (224 * Double(1 << (fine - 8))), g = 1 - r - b
            // 14 bits behind the point, of which the colours already have three.
            func whole(_ v: Double, _ s: Double) -> Int32 { Int32((v * s).rounded()) }
            bright = whole(y, 16384); plain = whole(c.isFull ? 255 / Double(1 << fine - 1) : 255 / (219 * Double(1 << (fine - 8))), 2048); red = whole(2 * (1 - r) * k, 2048); blue = whole(2 * (1 - b) * k, 2048)
            greenRed = whole(2 * (1 - r) * r / g * k, 2048); greenBlue = whole(2 * (1 - b) * b / g * k, 2048)
            black = c.isFull ? 0 : 16 << Int32(bits - 8)
        }
    }
    private func fill(_ range: Range<Int>, _ out: inout MutableSpan<UInt8>) {
        if frame.band(0).wide.isEmpty { return fill(range, &out, { $0.bytes }) { d, i, _ in SIMD8(truncatingIfNeeded: d.load(fromByteOffset: i, as: SIMD8<UInt8>.self)) } }
        fill(range, &out, { $0.wide }) { d, i, s in SIMD8(truncatingIfNeeded: d.load(fromByteOffset: i &* 2, as: SIMD8<UInt16>.self) &>> s) }
    }
    @inline(__always) private func fill<T: ConvertibleToBytes>(_ range: Range<Int>, _ out: inout MutableSpan<UInt8>, _ numbers: (Band) -> [T], _ load: (borrowing RawSpan, Int, UInt16) -> SIMD8<Int16>) {
        typealias I = SIMD8<Int32>
        // There is room for eight times twelve bits. What is finer can't be seen in eight.
        let fine = min(colorBits, 12), less = UInt16(colorBits - fine), fewer = frame.layout.fewer, isDirect = self.colors.matrix == 0
        let mix = Mix(colors, bits, fine, isLarge: height >= 720), w = width, middle: Int32 = isDirect ? 0 : 1 << Int32(fine - 1) * 8, cw = fewer.x == 1 ? (left & 1 + w + 1) >> 1 : w
        // One row of colours, four times as large, from two that are above and below each other, with room behind it.
        var u = [Int16](repeating: 0, count: cw + 24), v = u
        let plainBlack: Int32 = self.colors.isFull ? 0 : 128 << Int32(fine - 8), half = I(repeating: 8192), white = I(repeating: 255), clear = SIMD8<UInt32>(repeating: 0xFF00_0000), rowsOfColor = frame.layout.height >> fewer.y
        for r in range {
            let row = top + r, a = min(row >> fewer.y, rowsOfColor - 1), b = fewer.y == 0 ? a : min(max(row & 1 == 0 ? a - 1 : a + 1, 0), rowsOfColor - 1)
            func blend(_ plane: Int, _ to: inout [Int16]) {
                let (p, i) = frame.row(plane, a), (q, j) = frame.row(plane, b), ps = numbers(p), qs = numbers(q), s = ps.span.bytes, t = qs.span.bytes, near = i + left >> fewer.x, far = j + left >> fewer.x
                var m = to.mutableSpan
                do {
                    var d = m.mutableBytes, x = 0
                    while x < cw { d.storeBytes(of: load(s, near &+ x, less) &* 3 &+ load(t, far &+ x, less), toByteOffset: x &* 2, as: SIMD8<Int16>.self); x &+= 8 }
                }
                for k in cw..<cw + 9 { m[k] = m[cw - 1] }
            }
            blend(1, &u); blend(2, &v)
            let (band, start) = frame.row(0, row), ys = numbers(band), ySpan = ys.span.bytes, uSpan = u.span.bytes, vSpan = v.span.bytes, at = start + left, to = (r - range.lowerBound) * w * 4
            var d = out.mutableBytes, x = 0
            /// Eight colours for eight pixels, of which every other lies between two if there are only half as many.
            @inline(__always) func colors(_ s: borrowing RawSpan, _ x: Int) -> I {
                if fewer.x == 0 { return WideBlocks.wide(s.load(fromByteOffset: x &* 2, as: SIMD8<Int16>.self)) &* 2 &- middle }
                let i = x / 2, a = s.load(fromByteOffset: i &* 2, as: SIMD4<Int16>.self), b = s.load(fromByteOffset: i &* 2 &+ 2, as: SIMD4<Int16>.self)
                var c = SIMD8<Int16>(repeating: 0)
                c.evenHalf = a &* 2; c.oddHalf = a &+ b
                return WideBlocks.wide(c) &- middle
            }
            @inline(__always) func fit(_ v: I) -> SIMD8<UInt32> { let a = (v &+ half) &>> 14, b = a & ~(a &>> 31), k = (white &- b) &>> 31; return SIMD8<UInt32>(truncatingIfNeeded: b & ~k | white & k) }
            while x < w {
                let y = (WideBlocks.wide(load(ySpan, at &+ x, 0)) &- mix.black) &* mix.bright, cu = colors(uSpan, x), cv = colors(vSpan, x), red: SIMD8<UInt32>, green: SIMD8<UInt32>, blue: SIMD8<UInt32>
                if isDirect { red = fit((cv &- plainBlack) &* mix.plain); green = fit(y); blue = fit((cu &- plainBlack) &* mix.plain) }
                else { red = fit(y &+ cv &* mix.red); green = fit(y &- cu &* mix.greenBlue &- cv &* mix.greenRed); blue = fit(y &+ cu &* mix.blue) }
                let all = red | green &<< 8 | blue &<< 16 | clear
                if x &+ 8 <= w { d.storeBytes(of: all, toByteOffset: to &+ x &* 4, as: SIMD8<UInt32>.self) } else { for k in 0..<w &- x { d.storeBytes(of: all[k], toByteOffset: to &+ (x &+ k) &* 4, as: UInt32.self) } }
                x &+= 8
            }
        }
    }
}
