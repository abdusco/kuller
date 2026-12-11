import AppKit
import CoreGraphics
import SwiftUI

enum Decision { case pick, reject }
enum AppPhase { case culling, review }

@inline(__always) func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { min(max(v, lo), hi) }

struct NormalizedRect: Equatable, Codable {
    var x, y, width, height: CGFloat
    static let fullImage = NormalizedRect(x: 0, y: 0, width: 1, height: 1)
}

extension NSImage {
    /// Zero-copy sub-rect crop backed by `CGImage.cropping(to:)`.
    func cropped(to rect: NormalizedRect?) -> NSImage {
        guard let rect, rect != .fullImage, rect.width > 0, rect.height > 0 else { return self }
        let target = NSSize(width: rect.width * size.width, height: rect.height * size.height)
        guard target.width > 0, target.height > 0,
              let cg = cgImage(forProposedRect: nil, context: nil, hints: nil) else { return self }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let crop = CGRect(x: rect.x * w, y: (1 - rect.y - rect.height) * h, width: rect.width * w, height: rect.height * h)
            .integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard !crop.isEmpty, let sub = cg.cropping(to: crop) else { return self }
        return NSImage(cgImage: sub, size: target)
    }
}

struct ImageItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let isVirtualCopy: Bool
    let copyIndex: Int
    init(url: URL, isVirtualCopy: Bool = false, copyIndex: Int = 0) {
        self.url = url; self.isVirtualCopy = isVirtualCopy; self.copyIndex = copyIndex
    }
    var displayName: String {
        guard isVirtualCopy else { return url.lastPathComponent }
        let ext = url.pathExtension
        let name = "\(url.deletingPathExtension().lastPathComponent)_crop\(copyIndex)"
        return ext.isEmpty ? name : "\(name).\(ext)"
    }
}

enum AppIdentity {
    static let bundleID = "dev.abdus.kuller"
    static var preferences: UserDefaults {
        Bundle.main.bundleIdentifier == bundleID ? .standard : UserDefaults(suiteName: bundleID)!
    }
}

func zoomedCanvasFrame(imageSize: CGSize, around frame: CGRect, within screen: CGRect) -> CGRect {
    let w = min(imageSize.width, screen.width), h = min(imageSize.height, screen.height)
    return CGRect(x: clamp(frame.midX - w / 2, screen.minX, screen.maxX - w),
                  y: clamp(frame.midY - h / 2, screen.minY, screen.maxY - h), width: w, height: h)
}

func clampedImageOffset(_ offset: CGSize, imageSize: CGSize, viewport: CGSize) -> CGSize {
    let mx = max(0, (imageSize.width - viewport.width) / 2), my = max(0, (imageSize.height - viewport.height) / 2)
    return CGSize(width: clamp(offset.width, -mx, mx), height: clamp(offset.height, -my, my))
}

struct CropAspectRatio: Hashable, Codable, CaseIterable {
    let label: String
    let ratio: Double?
    static let original = CropAspectRatio(label: "Original", ratio: nil)
    static let free = CropAspectRatio(label: "Free", ratio: nil)
    static let r9x16 = custom(width: 9, height: 16), r10x16 = custom(width: 10, height: 16)
    static let r2x3 = custom(width: 2, height: 3), r3x4 = custom(width: 3, height: 4)
    static let r4x5 = custom(width: 4, height: 5), r1x1 = custom(width: 1, height: 1)
    static let r5x4 = custom(width: 5, height: 4), r4x3 = custom(width: 4, height: 3)
    static let r3x2 = custom(width: 3, height: 2), r16x10 = custom(width: 16, height: 10), r16x9 = custom(width: 16, height: 9)
    static let allCases: [CropAspectRatio] = [original, free, r9x16, r10x16, r2x3, r3x4, r4x5, r1x1, r5x4, r4x3, r3x2, r16x10, r16x9]
    static let digitShortcuts = Array(allCases.filter { $0 != .free }.prefix(9))

    static func custom(width: Double, height: Double) -> CropAspectRatio {
        let f: FloatingPointFormatStyle<Double> = .number.grouping(.never)
        return CropAspectRatio(label: "\(width.formatted(f)):\(height.formatted(f))", ratio: width / height)
    }
    func widthToHeight(imageAspect: CGFloat) -> CGFloat? { self == .original ? imageAspect : ratio.map { CGFloat($0) } }
    func cycled(forward: Bool, cases: [CropAspectRatio] = allCases) -> CropAspectRatio {
        guard !cases.isEmpty else { return self }
        guard let i = cases.firstIndex(of: self) else { return cases.first ?? .original }
        return cases[forward ? min(i + 1, cases.count - 1) : max(i - 1, 0)]
    }
}

enum CropMetrics { static let screenPadding: CGFloat = 64 }

enum FilePasteboard {
    static func copy(urls: [URL]) {
        guard !urls.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls.map { $0 as NSURL })
    }
}

enum BadgeUI {
    static let pickIcon = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Pick")
    static let rejectIcon = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Reject")
    static let cropIcon = NSImage(systemSymbolName: "crop", accessibilityDescription: "Cropped")
    static let deleteIcon = NSImage(systemSymbolName: "trash.circle.fill", accessibilityDescription: "Delete crop")

    static func badgeView(image: NSImage? = nil, radius: CGFloat = 9, symbolSize: CGFloat? = nil) -> NSImageView {
        let v = NSImageView()
        v.imageScaling = .scaleProportionallyUpOrDown; v.image = image; v.contentTintColor = .white
        if let symbolSize { v.symbolConfiguration = .init(pointSize: symbolSize, weight: .semibold) }
        v.wantsLayer = true; v.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor; v.layer?.cornerRadius = radius
        return v
    }

    static func deleteButton(target: AnyObject, action: Selector) -> NSButton {
        let b = NSButton()
        b.bezelStyle = .regularSquare; b.isBordered = false; b.imagePosition = .imageOnly
        b.image = deleteIcon; b.contentTintColor = .white; b.target = target; b.action = action
        b.wantsLayer = true; b.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor; b.layer?.cornerRadius = 9
        return b
    }
}

struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView(); v.material = material; v.blendingMode = .behindWindow; v.state = .active; return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) { if v.material != material { v.material = material } }
}
