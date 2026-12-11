import AppKit
import Combine
import CoreGraphics
import SwiftUI

final class CropSession: ObservableObject {
    @Published var aspectRatio: CropAspectRatio = .original
    var rect: NormalizedRect? { didSet { onRectChange?() } }
    var isSpaceHeld = false
    var onRectChange: (() -> Void)?
    private(set) var imageAspect: CGFloat = 1
    private(set) var pinnedImageSize: CGSize = .zero
    private(set) var sourcePixelSize: CGSize?

    func begin(committedRect: NormalizedRect?, imageAspect: CGFloat, availableSize: CGSize, sourcePixelSize: CGSize? = nil) {
        self.imageAspect = imageAspect; self.sourcePixelSize = sourcePixelSize; self.isSpaceHeld = false
        self.rect = committedRect ?? .fullImage
        let w = max(availableSize.width - 2 * CropMetrics.screenPadding, 1)
        let h = max(availableSize.height - 2 * CropMetrics.screenPadding, 1)
        self.pinnedImageSize = imageAspect > w / h ? CGSize(width: w, height: w / imageAspect) : CGSize(width: h * imageAspect, height: h)
        if committedRect == nil { setAspectRatio(aspectRatio) }
    }

    var normalizedTargetRatio: CGFloat? { aspectRatio.widthToHeight(imageAspect: imageAspect).map { $0 / imageAspect } }

    func setAspectRatio(_ newRatio: CropAspectRatio) {
        aspectRatio = newRatio
        guard let cur = rect, let real = newRatio.widthToHeight(imageAspect: imageAspect),
              pinnedImageSize.width > 0, pinnedImageSize.height > 0 else { return }
        let rw = cur.width * pinnedImageSize.width, rh = cur.height * pinnedImageSize.height
        let (nw, nh) = rw >= rh ? (rw, rw / real) : (rh * real, rh)
        var w = nw / pinnedImageSize.width, h = nh / pinnedImageSize.height
        if w > 1 { h /= w; w = 1 }; if h > 1 { w /= h; h = 1 }
        rect = NormalizedRect(x: clamp(cur.x + cur.width / 2 - w / 2, 0, 1 - w),
                              y: clamp(cur.y + cur.height / 2 - h / 2, 0, 1 - h), width: w, height: h)
    }

    func cycleAspectRatio(forward: Bool, presets: [CropAspectRatio] = CropAspectRatio.allCases) {
        let fixed = presets.filter { $0 != .free }
        if aspectRatio == .free, let cur = rect, cur.height > 0, pinnedImageSize.height > 0 {
            let real = (cur.width * pinnedImageSize.width) / (cur.height * pinnedImageSize.height)
            let nearest = fixed.min {
                abs(($0.widthToHeight(imageAspect: imageAspect) ?? 0) - real) < abs(($1.widthToHeight(imageAspect: imageAspect) ?? 0) - real)
            } ?? .original
            setAspectRatio(nearest); return
        }
        let next = aspectRatio.cycled(forward: forward, cases: fixed)
        if next != aspectRatio { setAspectRatio(next) }
    }
}

func cropImageRect(pinnedSize: CGSize, in bounds: CGRect) -> CGRect {
    CGRect(x: bounds.midX - pinnedSize.width / 2, y: bounds.midY - pinnedSize.height / 2, width: pinnedSize.width, height: pinnedSize.height)
}

func normalizedPoint(from p: CGPoint, in r: CGRect) -> CGPoint {
    guard r.width > 0, r.height > 0 else { return .zero }
    return CGPoint(x: clamp((p.x - r.minX) / r.width, 0, 1), y: clamp((p.y - r.minY) / r.height, 0, 1))
}

func viewRect(for rect: NormalizedRect, in r: CGRect) -> CGRect {
    CGRect(x: r.minX + rect.x * r.width, y: r.minY + rect.y * r.height, width: rect.width * r.width, height: rect.height * r.height)
}

struct CropOverlayView: NSViewRepresentable {
    @ObservedObject var session: CropSession
    func makeNSView(context: Context) -> CropOverlayNSView { let v = CropOverlayNSView(); v.session = session; return v }
    func updateNSView(_ v: CropOverlayNSView, context: Context) { v.session = session; v.needsDisplay = true }
}

final class CropOverlayNSView: NSView {
    var session: CropSession? { didSet { session?.onRectChange = { [weak self] in self?.needsDisplay = true }; needsDisplay = true } }

    private enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        var u: (x: CGFloat, y: CGFloat) {
            switch self { case .topLeft: (0, 1); case .topRight: (1, 1); case .bottomLeft: (0, 0); case .bottomRight: (1, 0) }
        }
    }
    private enum Edge: CaseIterable {
        case top, bottom, left, right
        var u: (x: CGFloat, y: CGFloat) {
            switch self { case .top: (0.5, 1); case .bottom: (0.5, 0); case .left: (0, 0.5); case .right: (1, 0.5) }
        }
        var horiz: Bool { self == .left || self == .right }
    }
    private enum DragMode {
        case move(NormalizedRect, CGPoint), resizeCorner(Corner, CGPoint, NormalizedRect)
        case resizeEdge(Edge, NormalizedRect, CGPoint), draw(CGPoint)
    }

    private var dragMode: DragMode?
    private var lastDragPoint: CGPoint?
    private var trackingArea: NSTrackingArea?
    private let handleSize: CGFloat = 12
    private static let dimFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)

    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { super.init(coder: coder); wantsLayer = true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area); trackingArea = area
    }

    private func pt(_ u: (x: CGFloat, y: CGFloat), in r: CGRect) -> CGPoint { CGPoint(x: r.minX + u.x * r.width, y: r.minY + u.y * r.height) }
    private func hit(_ p: CGPoint, _ c: CGPoint) -> Bool { abs(p.x - c.x) <= handleSize && abs(p.y - c.y) <= handleSize }

    override func draw(_ dirtyRect: NSRect) {
        guard let session, let rect = session.rect else { return }
        let box = viewRect(for: rect, in: cropImageRect(pinnedSize: session.pinnedImageSize, in: bounds))

        let outer = NSBezierPath(rect: bounds); outer.append(NSBezierPath(rect: box)); outer.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.78).setFill(); outer.fill()

        let grid = NSBezierPath()
        for f: CGFloat in [1 / 3, 2 / 3] {
            grid.move(to: CGPoint(x: box.minX + box.width * f, y: box.minY)); grid.line(to: CGPoint(x: box.minX + box.width * f, y: box.maxY))
            grid.move(to: CGPoint(x: box.minX, y: box.minY + box.height * f)); grid.line(to: CGPoint(x: box.maxX, y: box.minY + box.height * f))
        }
        NSColor.white.withAlphaComponent(dragMode != nil ? 0.45 : 0.22).setStroke(); grid.lineWidth = 0.75; grid.stroke()
        NSColor.white.withAlphaComponent(0.92).setStroke(); NSBezierPath(rect: box).stroke()

        // L-shaped corner brackets & slim edge pill bars.
        let arm = min(18, box.width * 0.28, box.height * 0.28), bar = min(22, box.width * 0.25, box.height * 0.25) * 0.5
        let path = NSBezierPath(); path.lineCapStyle = .round; path.lineJoinStyle = .round
        for c in Corner.allCases {
            let p = pt(c.u, in: box)
            path.move(to: CGPoint(x: p.x + (c.u.x == 0 ? arm : -arm), y: p.y)); path.line(to: p)
            path.line(to: CGPoint(x: p.x, y: p.y + (c.u.y == 0 ? arm : -arm)))
        }
        if bar > 4 {
            for e in Edge.allCases {
                let p = pt(e.u, in: box)
                if e.horiz { path.move(to: CGPoint(x: p.x, y: p.y - bar)); path.line(to: CGPoint(x: p.x, y: p.y + bar)) }
                else { path.move(to: CGPoint(x: p.x - bar, y: p.y)); path.line(to: CGPoint(x: p.x + bar, y: p.y)) }
            }
        }
        NSColor.black.withAlphaComponent(0.55).setStroke(); path.lineWidth = 5; path.stroke()
        NSColor.white.setStroke(); path.lineWidth = 2.75; path.stroke()

        if let src = session.sourcePixelSize, src.width > 0, src.height > 0 {
            let text = "\(max(1, Int((rect.width * src.width).rounded()))) × \(max(1, Int((rect.height * src.height).rounded())))"
            let attrs: [NSAttributedString.Key: Any] = [.font: Self.dimFont, .foregroundColor: NSColor.white.withAlphaComponent(0.92)]
            let sz = (text as NSString).size(withAttributes: attrs), pw = sz.width + 16, ph = sz.height + 6
            let py = box.minY - ph - 10 > 44 ? box.minY - ph - 10 : box.minY + 10
            let pill = CGRect(x: box.midX - pw / 2, y: py, width: pw, height: ph)
            let bg = NSBezierPath(roundedRect: pill, xRadius: ph / 2, yRadius: ph / 2)
            NSColor.black.withAlphaComponent(0.65).setFill(); bg.fill()
            NSColor.white.withAlphaComponent(0.18).setStroke(); bg.lineWidth = 0.5; bg.stroke()
            (text as NSString).draw(at: CGPoint(x: pill.minX + 8, y: pill.minY + 3), withAttributes: attrs)
        }
    }

    override func mouseMoved(with e: NSEvent) {
        if let content = window?.contentView,
           content.hitTest(content.superview?.convert(e.locationInWindow, from: nil) ?? e.locationInWindow) !== self {
            NSCursor.arrow.set(); return
        }
        updateCursor(at: convert(e.locationInWindow, from: nil))
    }

    private func updateCursor(at p: CGPoint) {
        guard let session, let rect = session.rect else { return }
        if session.isSpaceHeld { NSCursor.closedHand.set(); return }
        let box = viewRect(for: rect, in: cropImageRect(pinnedSize: session.pinnedImageSize, in: bounds))
        if Corner.allCases.contains(where: { hit(p, pt($0.u, in: box)) }) { NSCursor.crosshair.set() }
        else if let e = Edge.allCases.first(where: { hit(p, pt($0.u, in: box)) }) { (e.horiz ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set() }
        else if box.contains(p) { (dragMode != nil ? NSCursor.closedHand : NSCursor.openHand).set() }
        else { NSCursor.crosshair.set() }
    }

    override func mouseDown(with event: NSEvent) {
        guard let session, let rect = session.rect else { return }
        let p = convert(event.locationInWindow, from: nil)
        let box = viewRect(for: rect, in: cropImageRect(pinnedSize: session.pinnedImageSize, in: bounds))
        lastDragPoint = p
        if let c = Corner.allCases.first(where: { hit(p, pt($0.u, in: box)) }) {
            dragMode = .resizeCorner(c, pt((1 - c.u.x, 1 - c.u.y), in: box), rect)
        } else if let e = Edge.allCases.first(where: { hit(p, pt($0.u, in: box)) }) { dragMode = .resizeEdge(e, rect, p) }
        else if box.contains(p) { dragMode = .move(rect, p) } else { dragMode = .draw(p) }
        needsDisplay = true; updateCursor(at: p)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let session, let dragMode else { return }
        let p = convert(event.locationInWindow, from: nil)
        let img = cropImageRect(pinnedSize: session.pinnedImageSize, in: bounds)
        guard img.width > 0, img.height > 0 else { return }
        let norm = CGPoint(x: (p.x - img.minX) / img.width, y: (p.y - img.minY) / img.height), ratio = session.normalizedTargetRatio
        if session.isSpaceHeld, let last = lastDragPoint, translateForSpace(dragMode, to: p, from: last, in: img) {
            lastDragPoint = p; needsDisplay = true; return
        }
        switch dragMode {
        case .draw(let anchor): session.rect = rectFrom(normalizedPoint(from: anchor, in: img), norm, ratio: ratio)
        case .move(let sr, let sp):
            session.rect = NormalizedRect(x: clamp(sr.x + (p.x - sp.x) / img.width, 0, 1 - sr.width),
                                          y: clamp(sr.y + (p.y - sp.y) / img.height, 0, 1 - sr.height), width: sr.width, height: sr.height)
        case .resizeCorner(_, let opp, let sr):
            session.rect = event.modifierFlags.contains(.option)
                ? centeredResize(sr, w: 2 * abs(norm.x - (sr.x + sr.width / 2)), h: 2 * abs(norm.y - (sr.y + sr.height / 2)), ratio: ratio)
                : rectFrom(normalizedPoint(from: opp, in: img), norm, ratio: ratio)
        case .resizeEdge(let e, let sr, _):
            if event.modifierFlags.contains(.option) {
                let cx = sr.x + sr.width / 2, cy = sr.y + sr.height / 2
                var w = sr.width, h = sr.height
                switch e {
                case .left: w = max(2 * (cx - norm.x), 0.01); case .right: w = max(2 * (norm.x - cx), 0.01)
                case .bottom: h = max(2 * (cy - norm.y), 0.01); case .top: h = max(2 * (norm.y - cy), 0.01)
                }
                if let ratio { if e.horiz { h = w / ratio } else { w = h * ratio } }
                session.rect = centeredResize(sr, w: w, h: h, ratio: ratio)
            } else { session.rect = resized(sr, edge: e, to: norm, ratio: ratio) }
        }
        lastDragPoint = p; needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragMode = nil; lastDragPoint = nil; needsDisplay = true
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    private func translateForSpace(_ mode: DragMode, to p: CGPoint, from last: CGPoint, in img: CGRect) -> Bool {
        guard let session, let cur = session.rect, img.width > 0, img.height > 0 else { return false }
        let moved = NormalizedRect(x: clamp(cur.x + (p.x - last.x) / img.width, 0, 1 - cur.width),
                                   y: clamp(cur.y + (p.y - last.y) / img.height, 0, 1 - cur.height), width: cur.width, height: cur.height)
        session.rect = moved
        let dx = moved.x - cur.x, dy = moved.y - cur.y, vx = dx * img.width, vy = dy * img.height
        switch mode {
        case .draw(let a): dragMode = .draw(CGPoint(x: a.x + vx, y: a.y + vy))
        case .resizeCorner(let c, let o, let sr):
            dragMode = .resizeCorner(c, CGPoint(x: o.x + vx, y: o.y + vy), NormalizedRect(x: sr.x + dx, y: sr.y + dy, width: sr.width, height: sr.height))
        case .resizeEdge(let e, let sr, let sp):
            dragMode = .resizeEdge(e, NormalizedRect(x: sr.x + dx, y: sr.y + dy, width: sr.width, height: sr.height), CGPoint(x: sp.x + vx, y: sp.y + vy))
        case .move: break
        }
        return true
    }

    private func centeredResize(_ r: NormalizedRect, w: CGFloat, h: CGFloat, ratio: CGFloat?) -> NormalizedRect {
        let cx = r.x + r.width / 2, cy = r.y + r.height / 2, mw = 2 * min(cx, 1 - cx), mh = 2 * min(cy, 1 - cy)
        let nw = ratio.map { min(max(w, h * $0, 0.01), mw, mh * $0) } ?? clamp(w, 0.01, mw)
        let nh = ratio.map { nw / $0 } ?? clamp(h, 0.01, mh)
        return NormalizedRect(x: cx - nw / 2, y: cy - nh / 2, width: nw, height: nh)
    }

    private func rectFrom(_ a: CGPoint, _ b: CGPoint, ratio: CGFloat?) -> NormalizedRect {
        let w = ratio.map { min(max(abs(b.x - a.x), abs(b.y - a.y) * $0), 1, $0) } ?? min(abs(b.x - a.x), 1)
        let h = ratio.map { min(w / $0, 1) } ?? min(abs(b.y - a.y), 1)
        return NormalizedRect(x: clamp(b.x >= a.x ? a.x : a.x - w, 0, 1 - w), y: clamp(b.y >= a.y ? a.y : a.y - h, 0, 1 - h), width: w, height: h)
    }

    private func resized(_ r: NormalizedRect, edge: Edge, to p: CGPoint, ratio: CGFloat?) -> NormalizedRect {
        var n = r
        switch edge {
        case .left: n.width = clamp(r.x + r.width - p.x, 0.01, 1); case .right: n.width = clamp(p.x - r.x, 0.01, 1)
        case .bottom: n.height = clamp(r.y + r.height - p.y, 0.01, 1); case .top: n.height = clamp(p.y - r.y, 0.01, 1)
        }
        if edge.horiz {
            if let ratio {
                n.width = min(n.width, ratio); n.height = min(n.width / ratio, 1)
                n.y = clamp(r.y + r.height / 2 - n.height / 2, 0, 1 - n.height)
            }
            n.x = clamp(edge == .left ? r.x + r.width - n.width : r.x, 0, 1 - n.width)
        } else {
            if let ratio {
                n.height = min(n.height, 1 / ratio); n.width = min(n.height * ratio, 1)
                n.x = clamp(r.x + r.width / 2 - n.width / 2, 0, 1 - n.width)
            }
            n.y = clamp(edge == .bottom ? r.y + r.height - n.height : r.y, 0, 1 - n.height)
        }
        return n
    }
}
