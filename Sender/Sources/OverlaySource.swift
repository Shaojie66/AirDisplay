import AppKit
import CoreImage
import Compression

/// 仅在抓屏队列使用。Core Image 的原点在左下，线上像素从顶行开始。
final class PatchSource {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private var damage = DamageRegion()

    // 整组转换失败时必须发完整画面，不能漏掉部分变化。
    static func rectangles(_ value: Any?) -> [CGRect]? {
        if let rects = value as? [CGRect] { return rects }
        guard let dictionaries = value as? [NSDictionary] else { return nil }
        var rects = [CGRect]()
        for dictionary in dictionaries {
            guard let rect = CGRect(dictionaryRepresentation: dictionary) else { return nil }
            rects.append(rect)
        }
        return rects
    }

    func reset() { damage = DamageRegion() }

    func packet(_ buffer: CVPixelBuffer, changes: [CGRect]?, base: UInt64) -> Data? {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard let rect = damage.include(changes, in: bounds) else { return nil }
        var header = OverlayHeader(kind: .patch, base: base, x: Int(rect.minX), y: Int(rect.minY),
                                   width: Int(rect.width), height: Int(rect.height),
                                   canvasWidth: width, canvasHeight: height)
        let crop = CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height)
        let image = CIImage(cvPixelBuffer: buffer)
        var rgba = Data(count: header.byteCount)
        rgba.withUnsafeMutableBytes { bytes in
            context.render(image, toBitmap: bytes.baseAddress!, rowBytes: header.width * 4,
                           bounds: crop, format: .RGBA8, colorSpace: space)
        }
        var packet = Data(count: WireFormat.headerSize + header.byteCount)
        let n = packet.withUnsafeMutableBytes { dst in
            rgba.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress! + WireFormat.headerSize,
                                          src.count - 1, src.bindMemory(to: UInt8.self).baseAddress!,
                                          src.count, nil, COMPRESSION_LZ4_RAW)
            }
        }
        guard n > 0 else { return header.encoded() + rgba }
        header.compressedCount = n
        packet.count = WireFormat.headerSize + n
        packet.replaceSubrange(0..<WireFormat.headerSize, with: header.encoded())
        return packet
    }
}

@MainActor
final class CursorSource {
    private let display: CGDirectDisplayID
    private let width, height: Int
    private var last: OverlayHeader?
    private var pixels = Data()

    init(display: CGDirectDisplayID, width: Int, height: Int) {
        self.display = display
        self.width = width
        self.height = height
    }

    static func fittedSize(_ size: CGSize) -> CGSize {
        let limit = CGFloat(OverlayHeader.maxPixels)
        let w = ceil(size.width), h = ceil(size.height)
        guard w > 0, h > 0, w.isFinite, h.isFinite else { return .zero }
        let scale = min(1, sqrt(limit / (w * h)), limit / max(w, h))
        return CGSize(width: max(1, floor(w * scale)), height: max(1, floor(h * scale)))
    }

    func sample() -> Data? {
        let bounds = CGDisplayBounds(display)
        guard let position = CGEvent(source: nil)?.location, bounds.contains(position),
              let cursor = NSCursor.currentSystem else { return hide() }
        let sx = CGFloat(width) / bounds.width, sy = CGFloat(height) / bounds.height
        let size = cursor.image.size
        let fitted = Self.fittedSize(CGSize(width: size.width * sx, height: size.height * sy))
        let w = Int(fitted.width), h = Int(fitted.height)
        guard w > 0, h > 0, w * h <= OverlayHeader.maxPixels,
              let image = cursor.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return hide() }
        let x = min(width - 1, Int((position.x - bounds.minX) * sx))
        let y = min(height - 1, Int((position.y - bounds.minY) * sy))
        let shape = OverlayHeader(kind: .cursor, base: 0, x: x, y: y, width: w, height: h,
                                  canvasWidth: width, canvasHeight: height,
                                  hotX: min(w, max(0, Int(cursor.hotSpot.x * fitted.width / size.width))),
                                  hotY: min(h, max(0, Int(cursor.hotSpot.y * fitted.height / size.height))))
        var data = Data(count: shape.byteCount)
        let ok = data.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return hide() }
        defer { last = shape }
        if data == pixels, let last, last.width == w, last.height == h,
           last.hotX == shape.hotX, last.hotY == shape.hotY {
            guard last != shape else { return nil }
            return OverlayHeader(kind: .move, base: 0, x: x, y: y, width: 0, height: 0,
                                 canvasWidth: width, canvasHeight: height).encoded()
        }
        pixels = data
        return shape.encoded() + data
    }

    private func hide() -> Data? {
        guard last != nil else { return nil }
        last = nil
        pixels = Data()
        return OverlayHeader(kind: .hide, base: 0, x: 0, y: 0, width: 0, height: 0,
                             canvasWidth: width, canvasHeight: height).encoded()
    }
}
