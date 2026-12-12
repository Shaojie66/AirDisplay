import AppKit

/// 画面、补丁和光标的提交在主队列中按接收顺序执行。
final class OverlayDisplay: NSView {
    private let patch = CALayer()
    private let cursor = CALayer()
    private var base: (any PictureHeader)?
    private var patchRect = CGRect.zero
    private var cursorRect = CGRect.zero
    private var pendingShape: (OverlayHeader, Data)?
    private var pendingMove: OverlayHeader?
    private var hotspot = CGPoint.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.masksToBounds = true
        layer?.addSublayer(patch)
        layer?.addSublayer(cursor)
    }

    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setBase(_ header: (any PictureHeader)?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if header == nil || header?.frameNumber == 0 || base?.width != header?.width || base?.height != header?.height {
            cursor.contents = nil
        }
        base = header
        patch.contents = nil
        layoutImages()
        // 首帧解码失败时，Sender 可能只再发送位置。保留同一条流的最新形状和位置。
        if let header, header.frameNumber != 0, let (shape, bytes) = pendingShape {
            apply(shape, bytes: bytes)
            if let pendingMove { apply(pendingMove, bytes: Data()) }
        }
        pendingShape = nil
        pendingMove = nil
    }

    func apply(_ h: OverlayHeader, bytes: Data) {
        guard let base else {
            switch h.kind {
            case .cursor: pendingShape = (h, bytes); pendingMove = nil
            case .move: pendingMove = h
            case .hide: pendingShape = nil; pendingMove = nil
            case .patch: break
            }
            return
        }
        guard h.canvasWidth == base.width, h.canvasHeight == base.height else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        switch h.kind {
        case .patch:
            guard h.base == base.frameNumber else { return }
            patchRect = CGRect(x: h.x, y: h.y, width: h.width, height: h.height)
            patch.contents = h.image(bytes)
        case .hide:
            cursor.contents = nil
        case .cursor, .move:
            if h.kind == .cursor {
                cursor.contents = h.image(bytes)
                hotspot = CGPoint(x: h.hotX, y: h.hotY)
                cursorRect.size = CGSize(width: h.width, height: h.height)
            }
            cursorRect.origin = CGPoint(x: CGFloat(h.x) - hotspot.x, y: CGFloat(h.y) - hotspot.y)
        }
        layoutImages()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutImages()
        CATransaction.commit()
    }

    private func layoutImages() {
        guard let base, base.width > 0, base.height > 0 else { return }
        let w = CGFloat(base.width), h = CGFloat(base.height)
        let scale = min(bounds.width / w, bounds.height / h)
        func project(_ r: CGRect) -> CGRect {
            CGRect(x: bounds.midX + (r.minX - w / 2) * scale,
                   y: bounds.midY + (h / 2 - r.maxY) * scale,
                   width: r.width * scale, height: r.height * scale)
        }
        patch.frame = project(patchRect)
        cursor.frame = project(cursorRect)
    }
}
