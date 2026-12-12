import Foundation
import CoreVideo

/// ADR1 只定义 Air 15 的 NV12 视频范围。帧头及整数均为大端，Y 和 UV 紧密排列。
struct RawFrame: Equatable {
    static let magic: UInt32 = 0x41445231
    static let width = 2880, height = 1864
    static let size = width * height * 3 / 2
    let run: UInt64
    let number: UInt64
    let captureNs: UInt64

    static func parse(_ bytes: Data) -> Self? {
        guard bytes.count == WireFormat.headerSize else { return nil }
        var r = ByteReader(bytes)
        guard r.readBE(UInt32.self) == magic,
              Int(r.readBE(UInt16.self)) == width, Int(r.readBE(UInt16.self)) == height else { return nil }
        return Self(run: r.readBE(UInt64.self), number: r.readBE(UInt64.self), captureNs: r.readBE(UInt64.self))
    }

    func packet(_ pb: CVPixelBuffer) -> Data? {
        var data = Data(capacity: WireFormat.headerSize + Self.size)
        data.appendBE(Self.magic)
        data.appendBE(UInt16(Self.width))
        data.appendBE(UInt16(Self.height))
        data.appendBE(run)
        data.appendBE(number)
        data.appendBE(captureNs)
        guard Self.rows(pb, reading: true, { ptr, length in
            data.append(ptr.assumingMemoryBound(to: UInt8.self), count: length)
        }) else { return nil }
        return data
    }

    static func fill(_ pb: CVPixelBuffer, from data: Data) -> Bool {
        guard data.count == size else { return false }
        return data.withUnsafeBytes { raw in
            var offset = 0
            return rows(pb, reading: false) { ptr, length in
                memcpy(ptr, raw.baseAddress!.advanced(by: offset), length)
                offset += length
            }
        }
    }

    private static func rows(_ pb: CVPixelBuffer, reading: Bool,
                             _ body: (UnsafeMutableRawPointer, Int) -> Void) -> Bool {
        let flags: CVPixelBufferLockFlags = reading ? .readOnly : []
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetWidth(pb) == width, CVPixelBufferGetHeight(pb) == height,
              CVPixelBufferGetPlaneCount(pb) == 2,
              CVPixelBufferLockBaseAddress(pb, flags) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pb, flags) }
        for plane in 0...1 {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
            let count = height >> plane
            guard stride >= width, CVPixelBufferGetHeightOfPlane(pb, plane) == count,
                  let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane) else { return false }
            if stride == width { body(base, width * count) }
            else {
                for row in 0..<count { body(base.advanced(by: row * stride), width) }
            }
        }
        return true
    }
}

final class RawFramePool {
    private var pool: CVPixelBufferPool?

    func unpack(_ bytes: Data) -> CVPixelBuffer? {
        if pool == nil {
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: RawFrame.width, kCVPixelBufferHeightKey: RawFrame.height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == 0 else { return nil }
        }
        var buffer: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == 0,
              let buffer, RawFrame.fill(buffer, from: bytes) else { return nil }
        let propagate = CVAttachmentMode.shouldPropagate
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, propagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, propagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, propagate)
        return buffer
    }
}

extension RawFrame: PictureHeader {
    var frameNumber: UInt64 { number }
    var width: UInt16 { UInt16(Self.width) }
    var height: UInt16 { UInt16(Self.height) }
}
