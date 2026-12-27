// Film/Colors.swift
// Makes red, green and blue from brightness and two numbers for colour.

import _Concurrency

extension Picture {
    /// All pixels, row by row, each as red, green, blue and 255, in the colours that the film has.
    public func pixels() -> [UInt8] { rows(0..<height) }
    /// The same, made on several cores.
    public func concurrentPixels() async -> [UInt8] {
        let step = max((height + 15) / 16, 32) & ~1, count = (height + step - 1) / step
        if count < 2 { return pixels() }
        let parts = await withTaskGroup(of: (Int, [UInt8]).self) { group in
            for i in 0..<count { group.addTask { (i, rows(i * step..<min((i + 1) * step, height))) } }
            var all = [[UInt8]](repeating: [], count: count)
            for await (i, p) in group { all[i] = p }
            return all
        }
        var all: [UInt8] = []
        all.reserveCapacity(width * height * 4)
        for p in parts { all += p }
        return all
    }

    /// How much of both colours goes into red, green and blue, in 2048ths, and how much brighter a bit of brightness is.
    private struct Mix {
        var bright: Int32, red: Int32, greenBlue: Int32, greenRed: Int32, blue: Int32, black: Int32
        /// - Parameter bits: How fine the numbers are. Colours come eight times as large as they are.
        init(_ c: PictureColors, _ bits: Int, isLarge: Bool) {
            let (r, b): (Double, Double) = switch c.matrix { case 1: (0.2126, 0.0722); case 9, 10: (0.2627, 0.0593); case 4: (0.3, 0.11); case 7: (0.212, 0.087); case 2 where isLarge: (0.2126, 0.0722); default: (0.299, 0.114) }
            let most = Double(1 << bits - 1), step = Double(1 << (bits - 8)), y = c.isFull ? 255 / most : 255 / (219 * step), k = c.isFull ? 255 / most : 255 / (224 * step), g = 1 - r - b
            // 14 bits behind the point, of which the colours already have three.
            func whole(_ v: Double, _ s: Double) -> Int32 { Int32((v * s).rounded()) }
            bright = whole(y, 16384); red = whole(2 * (1 - r) * k, 2048); blue = whole(2 * (1 - b) * k, 2048)
            greenRed = whole(2 * (1 - r) * r / g * k, 2048); greenBlue = whole(2 * (1 - b) * b / g * k, 2048)
            black = c.isFull ? 0 : 16 << Int32(bits - 8)
        }
    }
    private func rows(_ range: Range<Int>) -> [UInt8] {
        switch frame {
        case .plain(let f):
            let l = f.layout
            return rows(range, f.planes.y, f.planes.u, f.planes.v, l, 8) { d, i in SIMD8(truncatingIfNeeded: d.load(fromByteOffset: i, as: SIMD8<UInt8>.self)) }
        case .wide(let f, let bits):
            return rows(range, f.planes[0], f.planes[1], f.planes[2], f.layout, bits[0]) { d, i in d.load(fromByteOffset: i &* 2, as: SIMD8<Int16>.self) }
        }
    }
    @inline(__always) private func rows<T: ConvertibleToBytes>(_ range: Range<Int>, _ ys: [T], _ us: [T], _ vs: [T], _ l: PictureLayout, _ bits: Int, _ load: (borrowing RawSpan, Int) -> SIMD8<Int16>) -> [UInt8] {
        typealias I = SIMD8<Int32>
        let mix = Mix(colors, bits, isLarge: height >= 720), w = width, stride = l.stride, colorStride = l.colorStride, middle = Int32(1 << (bits - 1) * 8), cw = (left & 1 + w + 1) >> 1
        // One row of colours, from two that are above and below each other, with room behind it.
        var u = [Int16](repeating: 0, count: cw + 24), v = u, out = [UInt8](repeating: 0, count: range.count * w * 4 + 32)
        let half = I(repeating: 8192), white = I(repeating: 255), clear = SIMD8<UInt32>(repeating: 0xFF00_0000), rowsOfColor = l.height / 2
        for r in range {
            let row = top + r, a = min(row >> 1, rowsOfColor - 1), b = min(max(row & 1 == 0 ? a - 1 : a + 1, 0), rowsOfColor - 1)
            func blend(_ p: [T], _ to: inout [Int16]) {
                let s = p.span.bytes, near = l.colorStart + a * colorStride + left >> 1, far = l.colorStart + b * colorStride + left >> 1
                var m = to.mutableSpan
                do {
                    var d = m.mutableBytes, x = 0
                    while x < cw { d.storeBytes(of: load(s, near &+ x) &* 3 &+ load(s, far &+ x), toByteOffset: x &* 2, as: SIMD8<Int16>.self); x &+= 8 }
                }
                for k in cw..<cw + 9 { m[k] = m[cw - 1] }
            }
            blend(us, &u); blend(vs, &v)
            let ySpan = ys.span.bytes, uSpan = u.span.bytes, vSpan = v.span.bytes, at = l.start + row * stride + left, to = (r - range.lowerBound) * w * 4
            var m = out.mutableSpan
            var d = m.mutableBytes, x = 0
            /// Eight colours for eight pixels, of which every other lies between two.
            @inline(__always) func colors(_ s: borrowing RawSpan, _ i: Int) -> I {
                let a = s.load(fromByteOffset: i &* 2, as: SIMD4<Int16>.self), b = s.load(fromByteOffset: i &* 2 &+ 2, as: SIMD4<Int16>.self)
                var c = SIMD8<Int16>(repeating: 0)
                c.evenHalf = a &* 2; c.oddHalf = a &+ b
                return WideBlocks.wide(c) &- middle
            }
            @inline(__always) func fit(_ v: I) -> SIMD8<UInt32> { let a = (v &+ half) &>> 14, b = a & ~(a &>> 31), k = (white &- b) &>> 31; return SIMD8<UInt32>(truncatingIfNeeded: b & ~k | white & k) }
            while x < w {
                let y = (WideBlocks.wide(load(ySpan, at &+ x)) &- mix.black) &* mix.bright, cu = colors(uSpan, x / 2), cv = colors(vSpan, x / 2)
                let red = fit(y &+ cv &* mix.red), green = fit(y &- cu &* mix.greenBlue &- cv &* mix.greenRed), blue = fit(y &+ cu &* mix.blue)
                let all = red | green &<< 8 | blue &<< 16 | clear
                if x &+ 8 <= w { d.storeBytes(of: all, toByteOffset: to &+ x &* 4, as: SIMD8<UInt32>.self) } else { for k in 0..<w &- x { d.storeBytes(of: all[k], toByteOffset: to &+ (x &+ k) &* 4, as: UInt32.self) } }
                x &+= 8
            }
        }
        out.removeLast(32)
        return out
    }
}
