import AppKit
import Combine
import SwiftUI

let arguments = Array(CommandLine.arguments.dropFirst())
let cliResult = arguments.isEmpty ? nil : CLI.run(arguments: arguments)

let app = NSApplication.shared
app.setActivationPolicy(.regular)
if let appIcon = KullerBranding.appIcon { app.applicationIconImage = appIcon }

let delegate = AppDelegate()
app.delegate = delegate
installMainMenu()

let launchImages: [ImageItem]
if arguments.isEmpty {
    guard let images = chooseLaunchImages() else { exit(2) }
    launchImages = images
} else {
    guard let cliResult else { exit(0) }
    launchImages = cliResult.images
    delegate.outputJSON = cliResult.outputJSON
}
let appState = AppState(items: launchImages)
delegate.appState = appState

let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1400, height: 900)
let defaultReviewSize = NSSize(width: 1100, height: 750)
let reviewMinWindowSize = NSSize(
    width: ImageGridMetrics.minimumColumnWidth * 2 + 1,
    height: 40 + 40 + ImageGridMetrics.itemSize.height + ImageGridMetrics.inset * 2 + 28
)

func fittedWindowSize(forImageSize s: CGSize) -> NSSize {
    guard s.width > 0, s.height > 0 else { return defaultReviewSize }
    let scale = min((visibleFrame.width * 0.85) / s.width, (visibleFrame.height * 0.85) / s.height)
    return NSSize(width: s.width * scale, height: s.height * scale)
}

func centeredRect(size: NSSize, around c: CGPoint) -> NSRect {
    NSRect(x: c.x - size.width / 2, y: c.y - size.height / 2, width: size.width, height: size.height)
}

let firstImageSize = appState.currentItem.flatMap { ThumbnailCache.quickPixelSize(of: $0.url) }
var canvasImageSize = firstImageSize ?? defaultReviewSize
let canvasWindow = NSWindow(
    contentRect: centeredRect(size: fittedWindowSize(forImageSize: canvasImageSize),
                              around: CGPoint(x: visibleFrame.midX, y: visibleFrame.midY)),
    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
    backing: .buffered, defer: false
)
canvasWindow.minSize = NSSize(width: 120, height: 90)
canvasWindow.title = "kuller"
if let firstImageSize { canvasWindow.aspectRatio = firstImageSize }
canvasWindow.titlebarAppearsTransparent = true
canvasWindow.isMovableByWindowBackground = false
canvasWindow.isOpaque = false
canvasWindow.backgroundColor = .clear
canvasWindow.hasShadow = true

func resizeCanvasWindow(toImageSize s: CGSize) {
    guard s.width > 0, s.height > 0, appState.phase == .culling, !appState.isCropping else { return }
    canvasImageSize = s
    appState.transform.reset()
    canvasWindow.minSize = NSSize(width: 120, height: 90)
    canvasWindow.aspectRatio = s
    let center = CGPoint(x: canvasWindow.frame.midX, y: canvasWindow.frame.midY)
    canvasWindow.setFrame(centeredRect(size: fittedWindowSize(forImageSize: s), around: center), display: false, animate: false)
}

func scaleCanvasWindow(byFactor factor: CGFloat) {
    let cur = canvasWindow.frame
    guard cur.width > 0, cur.height > 0, factor.isFinite, factor > 0 else { return }
    let screen = canvasWindow.screen?.visibleFrame ?? visibleFrame
    let imgSize = appState.transform.imageSize ?? cur.size
    let scale = min(max(factor, max(140 / imgSize.width, 105 / imgSize.height)),
                    max(screen.width / imgSize.width, screen.height / imgSize.height) * 16)
    guard abs(scale - 1) > 0.00001 else { return }
    let newSize = CGSize(width: imgSize.width * scale, height: imgSize.height * scale)
    if newSize.width > screen.width || newSize.height > screen.height {
        canvasWindow.resizeIncrements = NSSize(width: 1, height: 1)
    } else { canvasWindow.aspectRatio = canvasImageSize }
    appState.transform.imageSize = newSize
    canvasWindow.setFrame(zoomedCanvasFrame(imageSize: newSize, around: cur, within: screen), display: true, animate: false)
    appState.transform.offset = clampedImageOffset(
        CGSize(width: appState.transform.offset.width * scale, height: appState.transform.offset.height * scale),
        imageSize: newSize, viewport: canvasWindow.frame.size
    )
}

func resizeCanvasWindowForReview() {
    appState.transform.reset()
    canvasWindow.resizeIncrements = NSSize(width: 1, height: 1)
    canvasWindow.minSize = reviewMinWindowSize
    canvasWindow.setFrame(centeredRect(size: defaultReviewSize, around: CGPoint(x: visibleFrame.midX, y: visibleFrame.midY)),
                          display: true, animate: false)
}

var canvasFrameBeforeCrop: NSRect?
func setCropWindow(active: Bool) {
    let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    if active {
        guard appState.phase == .culling, canvasFrameBeforeCrop == nil else { return }
        canvasFrameBeforeCrop = canvasWindow.frame
        canvasWindow.styleMask.remove(.resizable)
        canvasWindow.setFrame(visibleFrame, display: true, animate: false)
        canvasWindow.isMovable = false
        for b in buttons { canvasWindow.standardWindowButton(b)?.isHidden = true }
    } else if let saved = canvasFrameBeforeCrop {
        canvasWindow.styleMask.insert(.resizable)
        canvasWindow.setFrame(saved, display: false, animate: false)
        canvasFrameBeforeCrop = nil
        canvasWindow.isMovable = true
        for b in buttons { canvasWindow.standardWindowButton(b)?.isHidden = false }
    }
}
appState.onExitCropWindow = { setCropWindow(active: false) }

let canvasWindowDelegate = CanvasWindowDelegate(appState: appState, reviewMinSize: reviewMinWindowSize)
canvasWindow.delegate = canvasWindowDelegate

let canvasHostingView = HoverTrackingHostingView(rootView: RootView(appState: appState))
canvasHostingView.sizingOptions = []
canvasHostingView.wantsLayer = true
canvasHostingView.layer?.backgroundColor = NSColor.clear.cgColor
canvasHostingView.onHoverChange = { hovering in
    guard appState.phase == .culling, let bar = canvasWindow.standardWindowButton(.closeButton)?.superview else { return }
    NSAnimationContext.runAnimationGroup { $0.duration = 0.18; bar.animator().alphaValue = hovering ? 1 : 0 }
}
canvasHostingView.allowsWindowInteraction = { appState.phase == .culling && !appState.isCropping }
canvasHostingView.onMagnify = { scaleCanvasWindow(byFactor: 1 + $0) }
canvasHostingView.onResetSize = { resizeCanvasWindow(toImageSize: canvasImageSize) }
canvasHostingView.allowsImagePanning = {
    guard let s = appState.transform.imageSize else { return false }
    return s.width > canvasWindow.frame.width + 0.5 || s.height > canvasWindow.frame.height + 0.5
}
canvasHostingView.onPan = { d in
    guard let s = appState.transform.imageSize else { return }
    appState.transform.offset = clampedImageOffset(
        CGSize(width: appState.transform.offset.width + d.width, height: appState.transform.offset.height + d.height),
        imageSize: s, viewport: canvasWindow.frame.size
    )
}
canvasWindow.contentView = canvasHostingView
canvasWindow.makeKeyAndOrderFront(nil)

func configureWindowChrome(for phase: AppPhase) {
    if phase == .culling {
        canvasWindow.styleMask.insert(.fullSizeContentView); canvasWindow.titlebarAppearsTransparent = true; canvasWindow.appearance = nil
    } else {
        canvasWindow.styleMask.remove(.fullSizeContentView); canvasWindow.titlebarAppearsTransparent = false
        canvasWindow.appearance = NSAppearance(named: .darkAqua)
        canvasWindow.standardWindowButton(.closeButton)?.superview?.alphaValue = 1
    }
}
configureWindowChrome(for: appState.phase)

func updateCanvasTitle(phase: AppPhase, item: ImageItem?) {
    canvasWindow.title = phase == .culling ? (item?.displayName ?? "kuller") : "Review"
}
updateCanvasTitle(phase: appState.phase, item: appState.currentItem)

let sidebarWindow = NSPanel(
    contentRect: NSRect(x: visibleFrame.minX, y: visibleFrame.minY, width: 140, height: visibleFrame.height),
    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
)
sidebarWindow.isMovableByWindowBackground = false; sidebarWindow.isOpaque = false
sidebarWindow.backgroundColor = .clear; sidebarWindow.level = .floating
sidebarWindow.hidesOnDeactivate = true; sidebarWindow.hasShadow = true
let sidebarHostingView = NSHostingView(rootView: ThumbnailStripView(appState: appState))
sidebarHostingView.wantsLayer = true; sidebarHostingView.layer?.backgroundColor = NSColor.clear.cgColor
sidebarWindow.contentView = sidebarHostingView
sidebarWindow.orderFront(nil)

var cancellables: Set<AnyCancellable> = []
appState.$currentIndex.sink { i in
    updateCanvasTitle(phase: appState.phase, item: appState.items.indices.contains(i) ? appState.items[i] : nil)
}.store(in: &cancellables)

appState.$isCropping.sink { cropping in
    DispatchQueue.main.async {
        guard appState.isCropping == cropping else { return }
        if cropping { sidebarWindow.orderOut(nil); setCropWindow(active: true) }
        else { setCropWindow(active: false); if appState.phase == .culling { sidebarWindow.orderFront(nil) } }
    }
}.store(in: &cancellables)

appState.$phase.sink { phase in
    updateCanvasTitle(phase: phase, item: appState.currentItem)
    DispatchQueue.main.async {
        configureWindowChrome(for: phase)
        if phase == .culling {
            sidebarWindow.orderFront(nil)
            if let item = appState.currentItem, let s = ThumbnailCache.quickPixelSize(of: item.url) { resizeCanvasWindow(toImageSize: s) }
        } else {
            sidebarWindow.orderOut(nil); resizeCanvasWindowForReview()
        }
    }
}.store(in: &cancellables)

app.activate(ignoringOtherApps: true)
app.run()
