import CoreMedia
import ScreenCaptureKit

/// 用 ScreenCaptureKit 只抓一块显示器。画面不变时系统不送新帧（只送 .idle），这里直接忽略。
final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Frame {
        let pixelBuffer: CVPixelBuffer
        let changes: [CGRect]?
        let pts: CMTime
        /// 这一帧在屏幕上出现的时刻（CLOCK_UPTIME_RAW 纳秒）
        let captureNs: UInt64
    }

    enum Failure: LocalizedError {
        case displayNotFound
        var errorDescription: String? { "ScreenCaptureKit 找不到目标显示器" }
    }

    @MainActor var onFrame: ((Frame) -> Void)?
    private var streamHandler: ((Frame) -> Void)?
    @MainActor var onStopped: ((Error) -> Void)?
    private var stopHandler: ((Error) -> Void)?

    private var stream: SCStream?
    private let stateLock = NSLock()
    private var acceptsFrames = false
    @MainActor private var generation: UInt64 = 0
    @MainActor private let transitions = CaptureTransitions()
    let queue = DispatchQueue(label: "airdisplay.capture", qos: .userInteractive)

    /// chroma444 = true 时抓 4:4:4（彩色小字更干净，码率更高）
    @MainActor
    func start(displayID: CGDirectDisplayID, pixelWidth: Int, pixelHeight: Int, fps: Int, chroma444: Bool = false, separateCursor: Bool = false) async throws {
        generation &+= 1
        let ticket = generation
        stateLock.withLock { acceptsFrames = false }
        let work = transitions.enqueue {
            guard self.generation == ticket else { throw CancellationError() }
            try await self.stopCurrentStream()
            guard self.generation == ticket else { throw CancellationError() }
            try await self.createStream(displayID: displayID, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                                        fps: fps, chroma444: chroma444, separateCursor: separateCursor, ticket: ticket)
        }
        try await work.value
    }

    @MainActor
    private func createStream(displayID: CGDirectDisplayID, pixelWidth: Int, pixelHeight: Int,
                              fps: Int, chroma444: Bool, separateCursor: Bool, ticket: UInt64) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard generation == ticket else { throw CancellationError() }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw Failure.displayNotFound
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = pixelWidth
        cfg.height = pixelHeight
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.pixelFormat = chroma444
            ? kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange  // NV12，编码器直接吃
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = !separateCursor
        cfg.queueDepth = 3
        cfg.capturesAudio = false

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        // 第一张 complete 帧可能早于 startCapture 返回，不能把静态桌面的首帧丢掉。
        stateLock.withLock {
            stream = s
            streamHandler = onFrame
            stopHandler = onStopped
            acceptsFrames = true
        }
        try await transitions.startCapture(on: queue, start: {
            try await s.startCapture()
        }, rollback: {
            stateLock.withLock { if stream === s { clearStream() } }
        })
        guard generation == ticket else { throw CancellationError() }
        let live = stateLock.withLock { () -> Bool in
            guard stream === s else { return false }
            acceptsFrames = true
            return true
        }
        guard live else { throw CancellationError() }
        Log.info("开始抓屏 displayID=\(displayID) \(pixelWidth)×\(pixelHeight) @\(fps)fps \(chroma444 ? "4:4:4" : "4:2:0")")
    }

    @MainActor
    func stop() async throws {
        generation &+= 1
        stateLock.withLock { acceptsFrames = false }
        let work = transitions.enqueue {
            try await self.stopCurrentStream()
        }
        try await work.value
    }

    @MainActor
    private func stopCurrentStream() async throws {
        if let s = stateLock.withLock({ stream }) {
            // 停止失败保留对象，下一次停止可重试；调用方不得移除仍可能被抓取的显示器。
            try await s.stopCapture()
            stateLock.withLock { if stream === s { clearStream() } }
            Log.info("停止抓屏")
        }
        // 即使异常停止已清空 stream，之前取得回调的帧仍可能正在渲染或编码。
        await drainFrameWork(queue)
    }

    // 仅在 stateLock 内调用。
    private func clearStream() {
        stream = nil
        streamHandler = nil
        stopHandler = nil
        acceptsFrames = false
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer
        else { return }

        let displayTime = (info[.displayTime] as? UInt64).map(Clock.machToNs) ?? Clock.nowNs()
        // 只在锁内核对流并取得该流绑定的回调。转换像素时不阻塞停止抓屏。
        let handler = stateLock.withLock { self.stream === stream && acceptsFrames ? streamHandler : nil }
        handler?(Frame(pixelBuffer: pb, changes: PatchSource.rectangles(info[.dirtyRects]), pts: sb.presentationTimeStamp, captureNs: displayTime))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let handler = stateLock.withLock { () -> ((Error) -> Void)? in
            guard self.stream === stream else { return nil }
            defer { clearStream() }
            return stopHandler
        }
        guard let handler else { return }
        Log.info("抓屏意外停止：\(error.localizedDescription)")
        handler(error)
    }
}
