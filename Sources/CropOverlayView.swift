import AppKit
import SwiftUI

/// The crop tool's mouse handling and drawing, done in AppKit rather than
/// with a SwiftUI DragGesture — following the same reasoning as
/// HoverTrackingHostingView (a gesture's translation is reported in the
/// view's own coordinate space, which invites feedback loops for anything
/// that also moves/resizes; here the drag state and the rect it's editing
/// both live in that same space, so tracking it manually keeps the math in
/// one place).
struct CropOverlayView: NSViewRepresentable {
    @ObservedObject var session: CropSession
    let onCommit: () -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> CropOverlayNSView {
        let view = CropOverlayNSView()
        view.session = session
        return view
    }

    func updateNSView(_ nsView: CropOverlayNSView, context: Context) {
        nsView.session = session
        nsView.needsDisplay = true
    }
}

final class CropOverlayNSView: NSView {
    var session: CropSession? {
        didSet { needsDisplay = true }
    }

    private enum DragMode {
        case move(startRect: NormalizedRect, startPoint: CGPoint)
        case resizeCorner(corner: Corner, opposite: CGPoint, startRect: NormalizedRect)
        case resizeEdge(edge: Edge, startRect: NormalizedRect, startPoint: CGPoint)
        case draw(anchor: CGPoint)
    }

    private enum Corner: CaseIterable { case topLeft, topRight, bottomLeft, bottomRight }
    private enum Edge: CaseIterable { case top, bottom, left, right }

    private var dragMode: DragMode?
    /// Previous pointer position, used to translate the crop while Space is
    /// held. Only meaningful between mouseDown and mouseUp.
    private var lastDragPoint: CGPoint?
    private let handleSize: CGFloat = 12

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let session, let rect = session.rect else { return }
        let imageRect = cropImageRect(pinnedSize: session.pinnedImageSize, in: bounds)
        let cropRectInView = viewRect(for: rect, in: imageRect)

        let outer = NSBezierPath(rect: bounds)
        outer.append(NSBezierPath(rect: cropRectInView))
        outer.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.8).setFill()
        outer.fill()

        NSColor.white.setStroke()
        let border = NSBezierPath(rect: cropRectInView)
        border.lineWidth = 1
        border.stroke()

        for corner in Corner.allCases {
            drawHandle(at: handleCenter(for: corner, in: cropRectInView))
        }
        for edge in Edge.allCases {
            drawHandle(at: handleCenter(for: edge, in: cropRectInView))
        }
    }

    private func drawHandle(at center: CGPoint) {
        let rect = CGRect(x: center.x - handleSize / 2, y: center.y - handleSize / 2, width: handleSize, height: handleSize)
        let path = NSBezierPath(rect: rect)
        NSColor.white.setFill()
        path.fill()
        NSColor.black.withAlphaComponent(0.6).setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    private func handleCenter(for corner: Corner, in rect: CGRect) -> CGPoint {
        switch corner {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.minY)
        }
    }

    private func handleCenter(for edge: Edge, in rect: CGRect) -> CGPoint {
        switch edge {
        case .top: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.minY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        }
    }

    // MARK: Mouse handling

    override func mouseDown(with event: NSEvent) {
        guard let session, let rect = session.rect else { return }
        let point = convert(event.locationInWindow, from: nil)
        let imageRect = cropImageRect(pinnedSize: session.pinnedImageSize, in: bounds)
        let cropRectInView = viewRect(for: rect, in: imageRect)
        lastDragPoint = point

        for corner in Corner.allCases {
            let center = handleCenter(for: corner, in: cropRectInView)
            if hitTest(point, center: center) {
                let opposite = oppositeCorner(of: corner, in: cropRectInView)
                dragMode = .resizeCorner(corner: corner, opposite: opposite, startRect: rect)
                return
            }
        }
        for edge in Edge.allCases {
            let center = handleCenter(for: edge, in: cropRectInView)
            if hitTest(point, center: center) {
                dragMode = .resizeEdge(edge: edge, startRect: rect, startPoint: point)
                return
            }
        }
        if cropRectInView.contains(point) {
            dragMode = .move(startRect: rect, startPoint: point)
        } else {
            dragMode = .draw(anchor: point)
        }
    }

    private func hitTest(_ point: CGPoint, center: CGPoint) -> Bool {
        abs(point.x - center.x) <= handleSize && abs(point.y - center.y) <= handleSize
    }

    private func oppositeCorner(of corner: Corner, in rect: CGRect) -> CGPoint {
        switch corner {
        case .topLeft: return CGPoint(x: rect.maxX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.minX, y: rect.minY)
        case .bottomLeft: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottomRight: return CGPoint(x: rect.minX, y: rect.maxY)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let session, let dragMode else { return }
        let point = convert(event.locationInWindow, from: nil)
        let imageRect = cropImageRect(pinnedSize: session.pinnedImageSize, in: bounds)
        guard imageRect.width > 0, imageRect.height > 0 else { return }
        // Keep the pointer's overshoot: it grows the crop back toward the
        // opposite edge after the dragged side reaches the image boundary.
        let dragNormalized = CGPoint(x: (point.x - imageRect.minX) / imageRect.width,
                                     y: (point.y - imageRect.minY) / imageRect.height)
        let ratio = session.normalizedTargetRatio

        // Space turns any resize — including drawing a fresh area — into a
        // move: the rect keeps its size and slides with the pointer until
        // Space is released, then resizing resumes from the moved rect.
        if session.isSpaceHeld, let lastDragPoint,
           translateForSpace(dragMode, to: point, from: lastDragPoint, in: imageRect) {
            self.lastDragPoint = point
            needsDisplay = true
            return
        }

        switch dragMode {
        case .draw(let anchor):
            let a = normalizedPoint(from: anchor, in: imageRect)
            session.rect = rectFrom(a, dragNormalized, ratio: ratio)

        case .move(let startRect, let startPoint):
            let deltaX = (point.x - startPoint.x) / imageRect.width
            let deltaY = (point.y - startPoint.y) / imageRect.height
            var newRect = startRect
            newRect.x = min(max(startRect.x + deltaX, 0), 1 - startRect.width)
            newRect.y = min(max(startRect.y + deltaY, 0), 1 - startRect.height)
            session.rect = newRect

        case .resizeCorner(_, let oppositeView, let startRect):
            if event.modifierFlags.contains(.option) {
                let center = CGPoint(x: startRect.x + startRect.width / 2,
                                     y: startRect.y + startRect.height / 2)
                session.rect = centeredResize(startRect,
                                              width: 2 * abs(dragNormalized.x - center.x),
                                              height: 2 * abs(dragNormalized.y - center.y), ratio: ratio)
            } else {
                let oppositeNormalized = normalizedPoint(from: oppositeView, in: imageRect)
                session.rect = rectFrom(oppositeNormalized, dragNormalized, ratio: ratio)
            }

        case .resizeEdge(let edge, let startRect, _):
            if event.modifierFlags.contains(.option) {
                let center = CGPoint(x: startRect.x + startRect.width / 2,
                                     y: startRect.y + startRect.height / 2)
                var width = startRect.width
                var height = startRect.height
                switch edge {
                case .left: width = max(2 * (center.x - dragNormalized.x), 0.01)
                case .right: width = max(2 * (dragNormalized.x - center.x), 0.01)
                case .bottom: height = max(2 * (center.y - dragNormalized.y), 0.01)
                case .top: height = max(2 * (dragNormalized.y - center.y), 0.01)
                }
                if let ratio {
                    switch edge {
                    case .left, .right: height = width / ratio
                    case .top, .bottom: width = height * ratio
                    }
                }
                session.rect = centeredResize(startRect, width: width, height: height, ratio: ratio)
            } else {
                session.rect = resized(startRect, edge: edge, to: dragNormalized, ratio: ratio)
            }
        }
        lastDragPoint = point
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragMode = nil
        lastDragPoint = nil
    }

    /// Slides the current rect by the pointer's movement since the previous
    /// drag event, preserving its size, and moves the drag's anchors by the
    /// same clamped amount. Without the anchor rebase, releasing Space would
    /// resize the rect back toward its pre-move shape (and jump).
    private func translateForSpace(_ mode: DragMode, to point: CGPoint, from lastPoint: CGPoint,
                                   in imageRect: CGRect) -> Bool {
        guard let session, let current = session.rect,
              imageRect.width > 0, imageRect.height > 0 else { return false }

        var moved = current
        moved.x = min(max(current.x + (point.x - lastPoint.x) / imageRect.width, 0), 1 - current.width)
        moved.y = min(max(current.y + (point.y - lastPoint.y) / imageRect.height, 0), 1 - current.height)
        session.rect = moved

        // Clamping at the image edge means the applied delta can be smaller
        // than the pointer's; anchors must follow the rect, not the pointer.
        let applied = CGPoint(x: moved.x - current.x, y: moved.y - current.y)
        let appliedInView = CGPoint(x: applied.x * imageRect.width, y: applied.y * imageRect.height)

        switch mode {
        case .draw(let anchor):
            dragMode = .draw(anchor: CGPoint(x: anchor.x + appliedInView.x,
                                             y: anchor.y + appliedInView.y))
        case .resizeCorner(let corner, let opposite, let startRect):
            dragMode = .resizeCorner(
                corner: corner,
                opposite: CGPoint(x: opposite.x + appliedInView.x, y: opposite.y + appliedInView.y),
                startRect: NormalizedRect(x: startRect.x + applied.x, y: startRect.y + applied.y,
                                          width: startRect.width, height: startRect.height)
            )
        case .resizeEdge(let edge, let startRect, let startPoint):
            dragMode = .resizeEdge(
                edge: edge,
                startRect: NormalizedRect(x: startRect.x + applied.x, y: startRect.y + applied.y,
                                          width: startRect.width, height: startRect.height),
                startPoint: CGPoint(x: startPoint.x + appliedInView.x,
                                    y: startPoint.y + appliedInView.y)
            )
        case .move:
            break
        }
        return true
    }

    /// Mirror the dragged handle around the original center. Stop at the
    /// nearest image boundary so the center stays fixed even on overshoot.
    private func centeredResize(_ rect: NormalizedRect, width: CGFloat, height: CGFloat,
                                ratio: CGFloat?) -> NormalizedRect {
        let centerX = rect.x + rect.width / 2
        let centerY = rect.y + rect.height / 2
        let maxWidth = 2 * min(centerX, 1 - centerX)
        let maxHeight = 2 * min(centerY, 1 - centerY)
        var width = width
        var height = height
        if let ratio {
            width = min(max(width, height * ratio, 0.01), maxWidth, maxHeight * ratio)
            height = width / ratio
        } else {
            width = min(max(width, 0.01), maxWidth)
            height = min(max(height, 0.01), maxHeight)
        }
        return NormalizedRect(x: centerX - width / 2, y: centerY - height / 2,
                              width: width, height: height)
    }

    /// Builds a rect from two normalized corner points, optionally
    /// constrained to `ratio`. Grow from the first corner until an edge
    /// hits the image, then shift the rect to accommodate further growth.
    private func rectFrom(_ a: CGPoint, _ b: CGPoint, ratio: CGFloat?) -> NormalizedRect {
        var width = min(abs(b.x - a.x), 1)
        var height = min(abs(b.y - a.y), 1)
        if let ratio {
            width = min(max(abs(b.x - a.x), abs(b.y - a.y) * ratio), 1, ratio)
            height = min(width / ratio, 1)
        }
        let x = b.x >= a.x ? a.x : a.x - width
        let y = b.y >= a.y ? a.y : a.y - height
        return NormalizedRect(x: min(max(x, 0), 1 - width),
                              y: min(max(y, 0), 1 - height),
                              width: width, height: height)
    }

    /// Single-edge resize with the same overshoot growth as corner drags.
    /// Keep the opposite edge fixed until the crop must shift to fit.
    private func resized(_ rect: NormalizedRect, edge: Edge, to point: CGPoint, ratio: CGFloat?) -> NormalizedRect {
        var newRect = rect
        switch edge {
        case .left:
            newRect.width = min(max(rect.x + rect.width - point.x, 0.01), 1)
        case .right:
            newRect.width = min(max(point.x - rect.x, 0.01), 1)
        case .bottom:
            newRect.height = min(max(rect.y + rect.height - point.y, 0.01), 1)
        case .top:
            newRect.height = min(max(point.y - rect.y, 0.01), 1)
        }

        switch edge {
        case .left, .right:
            if let ratio {
                newRect.width = min(newRect.width, ratio)
                newRect.height = min(newRect.width / ratio, 1)
                newRect.y = min(max(rect.y + rect.height / 2 - newRect.height / 2, 0), 1 - newRect.height)
            }
            let x = edge == .left ? rect.x + rect.width - newRect.width : rect.x
            newRect.x = min(max(x, 0), 1 - newRect.width)
        case .top, .bottom:
            if let ratio {
                newRect.height = min(newRect.height, 1 / ratio)
                newRect.width = min(newRect.height * ratio, 1)
                newRect.x = min(max(rect.x + rect.width / 2 - newRect.width / 2, 0), 1 - newRect.width)
            }
            let y = edge == .bottom ? rect.y + rect.height - newRect.height : rect.y
            newRect.y = min(max(y, 0), 1 - newRect.height)
        }
        return newRect
    }
}
