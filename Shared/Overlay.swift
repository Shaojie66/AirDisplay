import Foundation
import Compression
import CoreGraphics

/// 32 字节大端头，后接紧密排列、从上到下的预乘 RGBA8。位置以画面左上角为原点。
struct OverlayHeader: Equatable {
    static let magic: UInt32 = 0x4144_4F31 // ADO1
    static let maxPixels = 32768
    enum Kind: UInt8 { case patch = 1, cursor, move, hide }
    let kind: Kind
    let base: UInt64
    let x, y, width, height, canvasWidth, canvasHeight: Int
    var hotX = 0, hotY = 0
    // 头中第 5...7 字节为 LZ4 压缩长度。零表示未压缩。
    var compressedCount = 0
    var wireCount: Int { compressedCount == 0 ? byteCount : compressedCount }
    var byteCount: Int { width * height * 4 }

    func encoded() -> Data {
        var d = Data(capacity: 32)
        d.appendBE(Self.magic)
        d.append(kind.rawValue)
        d.append(UInt8(compressedCount >> 16))
        d.appendBE(UInt16(truncatingIfNeeded: compressedCount))
        d.appendBE(base)
        for value in [x, y, width, height, canvasWidth, canvasHeight, hotX, hotY] {
            d.appendBE(UInt16(value))
        }
        return d
    }

    static func parse(_ data: Data) -> Self? {
        guard data.count == 32 else { return nil }
        var r = ByteReader(data)
        guard r.readBE(UInt32.self) == magic, let kind = Kind(rawValue: r.readU8()) else { return nil }
        let compressed = Int(r.readU8()) << 16 | Int(r.readBE(UInt16.self))
        let base = r.readBE(UInt64.self)
        func value() -> Int { Int(r.readBE(UInt16.self)) }
        let x = value(), y = value(), w = value(), h = value(), cw = value(), ch = value()
        let hx = value(), hy = value()
        guard x < cw, y < ch, w * h <= maxPixels else { return nil }
        guard compressed == 0 || (kind == .patch && compressed < w * h * 4) else { return nil }
        switch kind {
        case .patch:
            guard w > 0, h > 0, x + w <= cw, y + h <= ch, hx == 0, hy == 0 else { return nil }
        case .cursor:
            guard w > 0, h > 0, hx <= w, hy <= h else { return nil }
        case .move, .hide:
            guard w == 0, h == 0, hx == 0, hy == 0 else { return nil }
        }
        return Self(kind: kind, base: base, x: x, y: y, width: w, height: h,
                    canvasWidth: cw, canvasHeight: ch, hotX: hx, hotY: hy, compressedCount: compressed)
    }

    func unpack(_ bytes: Data) -> Data? {
        guard bytes.count == wireCount else { return nil }
        guard compressedCount > 0 else { return bytes }
        // 多留一字节以检测被截断的超长输出。
        var raw = Data(count: byteCount + 1)
        let count = raw.withUnsafeMutableBytes { dst in
            bytes.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count,
                                          nil, COMPRESSION_LZ4_RAW)
            }
        }
        guard count == byteCount else { return nil }
        return raw.prefix(count)
    }

    func image(_ bytes: Data) -> CGImage? {
        guard byteCount > 0, bytes.count == byteCount,
              let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// 每次替换整块叠加层，包含自最近一次完整画面以来的全部变化。
struct DamageRegion {
    private(set) var rect = CGRect.null

    mutating func include(_ changes: [CGRect]?, in canvas: CGRect) -> CGRect? {
        guard let changes, !changes.isEmpty else { return nil }
        var next = rect
        for change in changes {
            guard !change.isEmpty, canvas.contains(change) else { return nil }
            next = next.union(change.integral)
            guard next.width * next.height <= CGFloat(OverlayHeader.maxPixels) else { return nil }
        }
        rect = next
        return next
    }
}
