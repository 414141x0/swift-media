// Film/FilmMaker.swift
// Makes the pictures of any film, one after the other or many at once.

import MediaBits
import _Concurrency

/// What there is to do for a picture.
enum FilmJob: Sendable { case h264(H264Job), hevc(HEVCJob), vp8(VP8Job), vp9(VP9Job), av1(AV1Job), grain(GrainJob) }

/// Makes one picture after the other, whatever kind of film they are of.
struct FilmMaker: ~Copyable {
    // They are large. Each is made when it is needed, and none is on the stack, of which tasks have little.
    private var h264: Home<H264Maker>?, hevc: Home<HEVCMaker>?, vp8: Home<VP8Maker>?
    private var vp9: Home<VP9Maker>?, av1: Home<AV1Maker>?, grain: Home<GrainMaker>?, kind = 0

    mutating func begin(_ j: FilmJob) {
        switch j {
        case .h264(let j): kind = 0; if h264 == nil { h264 = Home(H264Maker()) }; h264!.value.begin(j)
        case .hevc(let j): kind = 1; if hevc == nil { hevc = Home(HEVCMaker()) }; hevc!.value.begin(j)
        case .vp8(let j): kind = 2; if vp8 == nil { vp8 = Home(VP8Maker()) }; vp8!.value.begin(j)
        case .vp9(let j): kind = 3; if vp9 == nil { vp9 = Home(VP9Maker()) }; vp9!.value.begin(j)
        case .av1(let j): kind = 4; if av1 == nil { av1 = Home(AV1Maker()) }; av1!.value.begin(j)
        case .grain(let j): kind = 5; if grain == nil { grain = Home(GrainMaker()) }; grain!.value.begin(j)
        }
    }
    mutating func goOn() -> Progress { switch kind { case 0: h264!.value.goOn(); case 1: hevc!.value.goOn(); case 2: vp8!.value.goOn(); case 3: vp9!.value.goOn(); case 4: av1!.value.goOn(); default: grain!.value.goOn() } }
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
extension FilmJob { var frame: Frame { switch self { case .h264(let j): j.frame; case .hevc(let j): j.frame; case .vp8(let j): j.frame; case .vp9(let j): j.frame; case .av1(let j): j.frame; case .grain(let j): j.frame } } }

/// Hands out what there is to do, the first first. So nobody waits for a picture that nobody makes.
actor WorkQueue<Job: Sendable> {
    private var jobs: [Job] = [], waiting: [CheckedContinuation<Job?, Never>] = [], isClosed = false
    /// Whether something can be begun. What can't is asked again when more is wanted, which is when something else is done.
    private let isReady: @Sendable (Job) -> Bool

    init(isReady: @escaping @Sendable (Job) -> Bool = { _ in true }) { self.isReady = isReady }

    func add(_ j: Job) { jobs.append(j); serve() }
    func next() async -> Job? { isClosed ? nil : await withCheckedContinuation { waiting.append($0); serve() } }
    private func serve() { while !waiting.isEmpty, let i = jobs.firstIndex(where: isReady) { waiting.removeFirst().resume(returning: jobs.remove(at: i)) } }
    /// Says that nothing follows. What nobody has begun is left out.
    func close() { isClosed = true; jobs = []; for w in waiting { w.resume(returning: nil) }; waiting = [] }
}
