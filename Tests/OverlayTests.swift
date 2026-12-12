import AppKit
import CoreVideo

@main
struct OverlayTests {
    @MainActor static func main() {
        let canvas = CGRect(x: 0, y: 0, width: 2880, height: 1864)
        var region = DamageRegion()
        let small = CGRect(x: 11, y: 13, width: 200, height: 100)
        precondition(PatchSource.rectangles([NSValue(rect: small)]) == [small])
        precondition(PatchSource.rectangles([small.dictionaryRepresentation]) == [small])
        precondition(PatchSource.rectangles([small.dictionaryRepresentation as NSDictionary, NSDictionary()]) == nil)
        precondition(region.include([small], in: canvas) == small)
        precondition(region.include([small.offsetBy(dx: 1, dy: 0)], in: canvas)?.width == 201)
        for bad in [nil, [], [canvas], [small.offsetBy(dx: -20, dy: 0)]] as [[CGRect]?] {
            precondition(region.include(bad, in: canvas) == nil)
        }
        func header(_ kind: OverlayHeader.Kind, _ w: Int, _ h: Int, base: UInt64 = 2) -> OverlayHeader {
            OverlayHeader(kind: kind, base: base, x: 11, y: 13, width: w, height: h,
                          canvasWidth: 2880, canvasHeight: 1864)
        }
        for h in [header(.patch, 200, 100), header(.cursor, 32, 32), header(.move, 0, 0), header(.hide, 0, 0)] {
            precondition(OverlayHeader.parse(h.encoded()) == h)
            precondition(OverlayHeader.parse(h.encoded().dropLast()) == nil)
        }
        for h in [header(.move, 1, 1), header(.patch, 2880, 1), header(.cursor, 65535, 65535)] {
            precondition(OverlayHeader.parse(h.encoded()) == nil)
        }
        let view = OverlayDisplay(frame: CGRect(x: 0, y: 0, width: 1440, height: 932))
        let base = FrameHeader(isKeyframe: true, codec: .hevc, frameNumber: 2, captureTimeNs: 0,
                               width: 2880, height: 1864, payloadLength: 0)
        view.setBase(base)
        let layers = view.layer!.sublayers!
        let bytes = Data(repeating: 255, count: 80000)
        view.apply(header(.patch, 200, 100, base: 1), bytes: bytes)
        precondition(layers[0].contents == nil)
        view.apply(header(.patch, 200, 100), bytes: bytes)
        precondition(layers[0].contents != nil && layers[0].frame == CGRect(x: 5.5, y: 875.5, width: 100, height: 50))
        view.apply(header(.cursor, 10, 10), bytes: bytes.prefix(400))
        precondition(layers[1].contents != nil)
        let move = OverlayHeader(kind: .move, base: 0, x: 200, y: 300, width: 0, height: 0,
                                 canvasWidth: 2880, canvasHeight: 1864)
        view.apply(move, bytes: Data())
        precondition(layers[1].frame == CGRect(x: 100, y: 777, width: 5, height: 5))
        var next = base
        next.frameNumber += 1
        view.setBase(next)
        precondition(layers[0].contents == nil && layers[1].contents != nil)
        view.apply(header(.patch, 200, 100), bytes: bytes)
        precondition(layers[0].contents == nil)
        view.apply(header(.hide, 0, 0), bytes: Data())
        precondition(layers[1].contents == nil)
        view.apply(header(.cursor, 10, 10), bytes: bytes.prefix(400))
        view.setBase(nil)
        view.apply(header(.cursor, 10, 10), bytes: bytes.prefix(400))
        precondition(layers.allSatisfy { $0.contents == nil })
        view.apply(move, bytes: Data())
        view.setBase(base)
        precondition(layers[1].contents != nil && layers[1].frame.origin == CGPoint(x: 100, y: 777),
                     "Replay the pending cursor shape and position after a failed first decode")
        for reset in [false, true] {
            view.setBase(nil)
            view.apply(header(.cursor, 10, 10), bytes: bytes.prefix(400))
            if reset { view.setBase(nil) } else { view.apply(header(.hide, 0, 0), bytes: Data()) }
            view.setBase(base)
            precondition(layers[1].contents == nil, "Do not replay a hidden or disconnected cursor")
        }
        let large = CursorSource.fittedSize(CGSize(width: 300, height: 600))
        precondition(large.width > 0 && large.width * 2 == large.height && large.width * large.height <= 32768)
        for format in [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange] {
            var pixelBuffer: CVPixelBuffer?
            precondition(CVPixelBufferCreate(nil, 2880, 1864, format,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixelBuffer) == 0)
            let pb = pixelBuffer!
            CVPixelBufferLockBaseAddress(pb, [])
            for plane in 0...1 {
                let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                let ptr = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!
                memset(ptr, plane == 0 ? 16 : 128, stride * CVPixelBufferGetHeightOfPlane(pb, plane))
                if plane == 0 { memset(ptr.advanced(by: 13 * stride + 11), 235, 200) }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let source = PatchSource()
            let packet = source.packet(pb, changes: [small], base: 2)!
            let parsed = OverlayHeader.parse(packet.prefix(32))!
            precondition(parsed.compressedCount > 0 && parsed.byteCount == 80000 && parsed.base == 2)
            let raw = parsed.unpack(packet.dropFirst(32))!
            precondition(raw[0] > 230 && raw[800] < 20 && raw[3] == 255)
            precondition(parsed.unpack(packet.dropFirst(33)) == nil)
            precondition(parsed.unpack(Data(repeating: 0, count: parsed.wireCount)) == nil)
            source.reset()
            let single = source.packet(pb, changes: [CGRect(x: 11, y: 13, width: 1, height: 1)], base: 3)!
            let uncompressed = OverlayHeader.parse(single.prefix(32))!
            precondition(uncompressed.compressedCount == 0 && uncompressed.byteCount == 4)
            precondition(uncompressed.unpack(single.dropFirst(32)) == raw.prefix(4))
            source.reset()
            var times = [UInt64]()
            for _ in 0..<101 {
                let t = DispatchTime.now().uptimeNanoseconds
                let wire = source.packet(pb, changes: [small], base: 2)!
                precondition(wire.count == packet.count)
                times.append(DispatchTime.now().uptimeNanoseconds - t)
            }
            print("format", format, "200x100 median us", Double(times.sorted()[50]) / 1000)
        }
        print("Overlay tests passed")
    }
}
