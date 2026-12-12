import CoreVideo

/// 仅 server 队列访问。完整画面不依赖前一帧，积压时只保留最新一张。
final class RawStream {
    struct Capture {
        let buffer: CVPixelBuffer
        let time: UInt64
    }

    let run: UInt64
    let ticket: UInt64
    private enum Phase: Equatable {
        case idle
        case packing(RawFrame)
        case sent(RawFrame)
    }
    private var phase = Phase.idle
    private(set) var pending: Capture?
    private var next: UInt64 = 0
    var needsFull = true

    init(run: UInt64, ticket: UInt64) {
        self.run = run
        self.ticket = ticket
    }

    var patchBase: UInt64? {
        guard !needsFull, phase == .idle, next > 0 else { return nil }
        return next - 1
    }

    func offer(_ capture: Capture) -> RawFrame? {
        guard phase == .idle else { pending = capture; return nil }
        let header = RawFrame(run: run, number: next, captureNs: capture.time)
        next &+= 1
        phase = .packing(header)
        needsFull = false
        return header
    }

    // 预留帧号不代表已发出，打包期间不能接受确认或放行输入。
    func markSent(_ frame: RawFrame) -> Bool {
        guard phase == .packing(frame) else { return false }
        phase = .sent(frame)
        return true
    }

    func acknowledge(run: UInt64, number: UInt64) -> (RawFrame, Capture?)? {
        guard case .sent(let frame) = phase, run == self.run, frame.number == number else { return nil }
        phase = .idle
        defer { pending = nil }
        return (frame, pending)
    }
}
