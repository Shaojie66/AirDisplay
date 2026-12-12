import CoreVideo

/// 仅 server 队列访问。完整画面不依赖前一帧，积压时只保留最新一张。
final class RawStream {
    struct Capture {
        let buffer: CVPixelBuffer
        let time: UInt64
    }

    let run: UInt64
    let ticket: UInt64
    private(set) var waiting: RawFrame?
    private(set) var pending: Capture?
    private var next: UInt64 = 0
    var needsFull = true

    init(run: UInt64, ticket: UInt64) {
        self.run = run
        self.ticket = ticket
    }

    var patchBase: UInt64? {
        guard !needsFull, waiting == nil, next > 0 else { return nil }
        return next - 1
    }

    func offer(_ capture: Capture) -> RawFrame? {
        guard waiting == nil else { pending = capture; return nil }
        let header = RawFrame(run: run, number: next, captureNs: capture.time)
        next &+= 1
        waiting = header
        needsFull = false
        return header
    }

    func acknowledge(run: UInt64, number: UInt64) -> (RawFrame, Capture?)? {
        guard let frame = waiting, run == self.run, frame.number == number else { return nil }
        waiting = nil
        defer { pending = nil }
        return (frame, pending)
    }
}
