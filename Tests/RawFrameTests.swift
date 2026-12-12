import CoreVideo
import Foundation

@main
struct RawFrameTests {
    static func main() {
        let header = RawFrame(run: 20, number: 3, captureNs: 99)
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferBytesPerRowAlignmentKey: 512]
        precondition(CVPixelBufferCreate(nil, RawFrame.width, RawFrame.height,
                     kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb) == 0)
        let source = pb!
        CVPixelBufferLockBaseAddress(source, [])
        for plane in 0...1 {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
            precondition(stride > RawFrame.width)
            let ptr = CVPixelBufferGetBaseAddressOfPlane(source, plane)!
            for row in 0..<CVPixelBufferGetHeightOfPlane(source, plane) {
                let line = ptr.advanced(by: row * stride)
                memset(line, 255, stride)
                memset(line, Int32((row + plane) % 250), RawFrame.width)
            }
        }
        CVPixelBufferUnlockBaseAddress(source, [])
        let packet = header.packet(source)!
        precondition(packet.count == 32 + 8052480)
        precondition(RawFrame.parse(packet.prefix(32)) == header)
        precondition(RawFrame.parse(packet.prefix(31)) == nil)
        var invalid = packet.prefix(32)
        invalid[5] ^= 1
        precondition(RawFrame.parse(invalid) == nil)
        let payload = packet.dropFirst(32)
        precondition(!payload.contains(255), "Do not transmit capture buffer row padding")
        var pool = RawFramePool()
        precondition(pool.unpack(payload.dropLast()) == nil)
        let decoded = pool.unpack(payload)!
        precondition(header.packet(decoded) == packet)
        let released = { [weak pool] in pool == nil }
        pool = RawFramePool()
        precondition(released(), "Displayed buffers must not retain the old stream pool")
        let fresh = pool.unpack(Data(repeating: 0, count: payload.count))!
        precondition(header.packet(fresh) != packet && header.packet(decoded) == packet)
        let ack = ControlMessage(kind: .rawPresented, a: header.run, b: header.number).encoded()
        precondition(ack.count == WireFormat.headerSize && RawFrame.parse(ack) == nil)
        let received = ControlMessage(ack)!
        precondition(received.kind == .rawPresented && received.a == header.run && received.b == header.number)
        precondition(!ControlMessage.isControl(packet.prefix(32)) && FrameHeader(packet.prefix(32)) == nil)
        let flow = RawStream(run: 20, ticket: 5)
        precondition(flow.patchBase == nil)
        let first = flow.offer(.init(buffer: source, time: 1))!
        precondition(first.number == 0 && flow.patchBase == nil)
        precondition(flow.acknowledge(run: 20, number: 0) == nil, "Packing must not unlock input")
        precondition(!flow.markSent(header))
        for t: UInt64 in 2...9 { precondition(flow.offer(.init(buffer: source, time: t)) == nil) }
        precondition(flow.markSent(first) && !flow.markSent(first))
        precondition(flow.offer(.init(buffer: source, time: 10)) == nil)
        precondition(flow.acknowledge(run: 19, number: 0) == nil)
        precondition(flow.acknowledge(run: 20, number: 1) == nil)
        let (_, pending) = flow.acknowledge(run: 20, number: 0)!
        precondition(pending?.time == 10)
        let second = flow.offer(pending!)!
        precondition(second.number == 1 && !flow.markSent(first))
        precondition(flow.acknowledge(run: 20, number: 1) == nil && flow.markSent(second))
        precondition(flow.acknowledge(run: 20, number: 0) == nil && flow.patchBase == nil)
        precondition(flow.acknowledge(run: 20, number: 1) != nil && flow.patchBase == 1)
        flow.needsFull = true
        precondition(flow.patchBase == nil)
        let third = flow.offer(.init(buffer: source, time: 11))!
        flow.needsFull = true
        precondition(flow.markSent(third) && flow.acknowledge(run: 20, number: 2) != nil)
        precondition(flow.patchBase == nil, "Refresh requested during packing must survive ACK")
        print("PASS: NV12 stride, round trip, bounds, stale ACKs, latest capture and patch base")
    }
}
