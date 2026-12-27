// Film/FilmMaker.swift
// Makes the pictures of any film, one after the other or many at once.

import _Concurrency

/// What there is to do for a picture.
enum FilmJob: Sendable { case h264(H264Job), hevc(HEVCJob), vp8(VP8Job), vp9(VP9Job) }

/// Makes one picture after the other, whatever kind of film they are of.
struct FilmMaker: ~Copyable {
    private var plain = H264Maker(), wide = HEVCMaker(), vp8 = VP8Maker(), vp9 = VP9Maker(), kind = 0

    mutating func begin(_ j: FilmJob) {
        switch j { case .h264(let j): kind = 0; plain.begin(j); case .hevc(let j): kind = 1; wide.begin(j); case .vp8(let j): kind = 2; vp8.begin(j); case .vp9(let j): kind = 3; vp9.begin(j) }
    }
    mutating func goOn() -> Progress { switch kind { case 0: plain.goOn(); case 1: wide.goOn(); case 2: vp8.goOn(); default: vp9.goOn() } }
    /// Makes a picture for which all others that it needs are done.
    mutating func make(_ j: FilmJob) {
        begin(j)
        while true { switch goOn() { case .done: return; case .more: continue; case .waits: preconditionFailure("A picture comes before what it is made from") } }
    }
    /// Makes a picture while others are made elsewhere.
    mutating func makeConcurrently(_ j: FilmJob, _ frame: Frame) async {
        begin(j)
        while true {
            switch goOn() {
            case .done: return
            case .more: await frame.ring()
            case .waits(let f, let band): await f.wait(for: band)
            }
        }
    }
}
extension FilmJob { var frame: Frame { switch self { case .h264(let j): j.frame; case .hevc(let j): j.frame; case .vp8(let j): j.frame; case .vp9(let j): j.frame } } }

/// Hands out what there is to do, the first first. So nobody waits for a picture that nobody makes.
actor FilmQueue {
    private var jobs: [FilmJob] = [], waiting: [CheckedContinuation<FilmJob?, Never>] = [], isClosed = false
    func add(_ j: FilmJob) { if waiting.isEmpty { jobs.append(j) } else { waiting.removeFirst().resume(returning: j) } }
    func next() async -> FilmJob? {
        if !jobs.isEmpty { return jobs.removeFirst() }
        return isClosed ? nil : await withCheckedContinuation { waiting.append($0) }
    }
    /// Says that nothing follows. What nobody has begun is left out.
    func close() { isClosed = true; jobs = []; for w in waiting { w.resume(returning: nil) }; waiting = [] }
}
