import AppKit
import SwiftUI

struct RootView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        Group {
            if appState.phase == .culling { CullingView(appState: appState).ignoresSafeArea() }
            else { ReviewView(appState: appState) }
        }
        .onAppear { prefetch() }
        .onChange(of: appState.currentIndex) { _, _ in prefetch() }
        .onChange(of: appState.items) { _, _ in prefetch() }
        .onChange(of: appState.phase) { _, _ in prefetch() }
        .onDisappear { ThumbnailCache.shared.cancelPrefetching() }
    }

    private func prefetch() {
        if appState.phase == .culling { ThumbnailCache.shared.prefetch(items: appState.items, currentIndex: appState.currentIndex) }
        else { ThumbnailCache.shared.cancelPrefetching() }
    }
}

struct CullingView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var prefs = AppPreferences.shared
    @StateObject private var cropSession = CropSession()
    @State private var keyMonitor: KeyMonitor?
    @State private var props: ImageProperties?
    @State private var propsID = UUID()
    private static let spaceKey: UInt16 = 49

    var body: some View {
        ZStack {
            ImageViewerView(
                item: appState.currentItem,
                pinnedSize: appState.isCropping ? cropSession.pinnedImageSize : nil,
                cropRect: appState.isCropping ? nil : appState.currentItem.flatMap { appState.cropRects[$0.id] },
                transform: appState.transform
            )
            if appState.isCropping { CropOverlayView(session: cropSession) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) { if appState.isCropping { cropToolbar } }
        .overlay(alignment: .bottom) { if appState.isCropping { cropHint } }
        .overlay(alignment: .bottomTrailing) {
            ZStack {
                if let props {
                    ImagePropertiesView(properties: props)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
                }
            }.animation(.easeOut(duration: 0.16), value: props != nil)
        }
        .task(id: propsID) {
            guard props != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { props = nil }
        }
        .onChange(of: appState.currentItem?.id) { _, _ in dismissProps() }
        .onChange(of: appState.isCropping) { _, _ in dismissProps() }
        .onAppear {
            keyMonitor = KeyMonitor(
                handler: { [appState] in handleKeyDown($0, appState: appState) },
                keyUpHandler: { [appState] in
                    guard $0.keyCode == Self.spaceKey else { return false }
                    cropSession.isSpaceHeld = false; return appState.isCropping
                }
            )
        }
        .onDisappear { dismissProps(); keyMonitor?.stop(); keyMonitor = nil }
    }

    private var cropToolbar: some View {
        HStack {
            Spacer()
            HStack(spacing: 10) {
                Menu {
                    ForEach(prefs.cropPresets, id: \.self) { r in
                        Button { cropSession.setAspectRatio(r) } label: {
                            if r == cropSession.aspectRatio { Label(r.label, systemImage: "checkmark") } else { Text(r.label) }
                        }
                    }
                } label: {
                    Label(cropSession.aspectRatio.label, systemImage: "aspectratio").font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                }.menuStyle(.borderlessButton).fixedSize()
                Rectangle().fill(.white.opacity(0.18)).frame(width: 1, height: 14)
                Button("Cancel") { finishCrop() }.buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                Button("Crop") { commitCrop() }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4).background(Color.accentColor, in: Capsule())
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(.ultraThinMaterial.opacity(0.92), in: Capsule()).background(Color.black.opacity(0.55), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.35), radius: 12, y: 4).allowsHitTesting(true)
            Spacer()
        }.padding(.top, 14).allowsHitTesting(false)
    }

    private var cropHint: some View {
        HStack(spacing: 12) {
            ForEach([("\(prefs.hint(.nextRatio)) / \(prefs.hint(.previousRatio))", "ratio"), ("⌥ + drag", "center"),
                     ("Space", "move"), (prefs.hint(.confirmCrop), "confirm"), (prefs.hint(.cancelCrop), "cancel")], id: \.1) { k, l in
                HStack(spacing: 4) {
                    Text(k).font(.system(size: 10.5, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.92))
                    Text(l).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.58))
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 6).background(Color.black.opacity(0.6), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5)).padding(.bottom, 16).allowsHitTesting(false)
    }

    private func enterCrop() {
        guard let cur = appState.currentItem else { return }
        let px = ThumbnailCache.quickPixelSize(of: cur.url)
        let screen = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1400, height: 900)
        cropSession.begin(committedRect: appState.cropRects[cur.id], imageAspect: px.map { $0.width / $0.height } ?? 1,
                          availableSize: screen.size, sourcePixelSize: px)
        appState.isCropping = true
    }

    private func commitCrop() {
        defer { finishCrop() }
        guard let cur = appState.currentItem, let rect = cropSession.rect else { return }
        if cur.isVirtualCopy { appState.cropRects[cur.id] = rect }
        else if rect != .fullImage { appState.jumpTo(appState.insertVirtualCopy(of: cur, cropRect: rect)) }
    }

    private func finishCrop() { cropSession.isSpaceHeld = false; appState.onExitCropWindow(); appState.isCropping = false }
    private func dismissProps() { props = nil; propsID = UUID() }

    private func handleKeyDown(_ e: NSEvent, appState: AppState) -> Bool {
        if handleCropKey(e, appState: appState) || handleGlobalShortcuts(e, appState: appState) { return true }
        if prefs.matches(.submit, e) { appState.submit(); return true }
        if prefs.matches(.previous, e) { appState.goToPrevious(); return true }
        if prefs.matches(.next, e) { appState.goToNext(); return true }
        guard let cur = appState.currentItem else { return false }
        if prefs.matches(.info, e) {
            if !e.isARepeat {
                if props != nil { dismissProps() }
                else { props = ImageProperties(item: cur, cropRect: appState.cropRects[cur.id]); propsID = UUID() }
            }
            return true
        }
        if prefs.matches(.pick, e) { appState.decide(cur, .pick); return true }
        if prefs.matches(.reject, e) { appState.decide(cur, .reject); return true }
        return false
    }

    private func handleCropKey(_ e: NSEvent, appState: AppState) -> Bool {
        if !appState.isCropping { guard prefs.matches(.crop, e) else { return false }; enterCrop(); return true }
        if e.keyCode == Self.spaceKey { cropSession.isSpaceHeld = true; return true }
        if prefs.matches(.confirmCrop, e) { commitCrop(); return true }
        if prefs.matches(.cancelCrop, e) { finishCrop(); return true }
        if prefs.matches(.crop, e) { if !e.isARepeat { finishCrop() }; return true }
        if prefs.matches(.nextRatio, e) { cropSession.cycleAspectRatio(forward: true, presets: prefs.cropPresets); return true }
        if prefs.matches(.previousRatio, e) { cropSession.cycleAspectRatio(forward: false, presets: prefs.cropPresets); return true }
        if prefs.matches(.freeRatio, e) { cropSession.setAspectRatio(.free); return true }
        for a in ShortcutAction.ratioActions where prefs.matches(a, e) {
            if let i = a.presetIndex, prefs.digitPresets.indices.contains(i) { cropSession.setAspectRatio(prefs.digitPresets[i]) }
            return true
        }
        return true
    }
}

struct ImageViewerView: View {
    let item: ImageItem?
    var pinnedSize: CGSize?
    var cropRect: NormalizedRect?
    @ObservedObject var transform: CanvasTransform = .inert
    var imageCache: ThumbnailCache = .shared
    @State private var image: NSImage?
    @State private var loadID = UUID()

    var body: some View {
        let zoomed = pinnedSize == nil ? transform.imageSize : nil, offset = pinnedSize == nil ? transform.offset : .zero
        GeometryReader { geo in
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(width: zoomed?.width ?? geo.size.width, height: zoomed?.height ?? geo.size.height)
                    .position(x: geo.size.width / 2 + offset.width, y: geo.size.height / 2 + offset.height)
            } else { ProgressView().controlSize(.small).position(x: geo.size.width / 2, y: geo.size.height / 2) }
        }
        .frame(maxWidth: pinnedSize == nil ? .infinity : nil, maxHeight: pinnedSize == nil ? .infinity : nil)
        .frame(width: pinnedSize?.width, height: pinnedSize?.height)
        .clipped().contentShape(Rectangle())
        .onAppear { load(item) }
        .onChange(of: item) { _, newItem in load(newItem) }
        .onChange(of: cropRect) { _, _ in load(item) }
        .onDisappear { loadID = UUID() }
    }

    private func load(_ item: ImageItem?) {
        let reqID = UUID(); loadID = reqID
        guard let item else { image = nil; return }
        let cropRect = self.cropRect
        var sized = false
        if var s = ThumbnailCache.quickPixelSize(of: item.url), s.width > 0, s.height > 0 {
            if let cropRect, cropRect.width > 0, cropRect.height > 0 { s.width *= cropRect.width; s.height *= cropRect.height }
            resizeCanvasWindow(toImageSize: s); sized = true
        }
        if let full = imageCache.cachedFullImage(for: item.url) {
            let disp = full.cropped(to: cropRect); image = disp
            if !sized, disp.size.width > 0, disp.size.height > 0 { resizeCanvasWindow(toImageSize: disp.size) }
            return
        }
        image = imageCache.cachedThumbnail(for: item.url)?.cropped(to: cropRect)
        var fullLoaded = false
        imageCache.thumbnail(for: item.url) { loaded in guard loadID == reqID, !fullLoaded else { return }; image = loaded?.cropped(to: cropRect) }
        imageCache.fullImage(for: item.url) { loaded in
            guard loadID == reqID, let loaded else { return }
            fullLoaded = true
            let disp = loaded.cropped(to: cropRect); image = disp
            if !sized, disp.size.width > 0, disp.size.height > 0 { resizeCanvasWindow(toImageSize: disp.size) }
        }
    }
}

private extension CanvasTransform { static let inert = CanvasTransform() }

struct ImageProperties {
    let name, dimensions, created, modified: String
    init(item: ImageItem, cropRect: NormalizedRect?) {
        name = item.displayName
        let v = try? item.url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        created = v?.creationDate?.formatted(date: .abbreviated, time: .standard) ?? "Unavailable"
        modified = v?.contentModificationDate?.formatted(date: .abbreviated, time: .standard) ?? "Unavailable"
        if let s = ThumbnailCache.quickPixelSize(of: item.url), s.width > 0, s.height > 0 {
            let r = cropRect ?? .fullImage
            let px = CGRect(x: r.x * s.width, y: (1 - r.y - r.height) * s.height, width: r.width * s.width, height: r.height * s.height)
                .integral.intersection(CGRect(origin: .zero, size: s))
            dimensions = "\(Int(px.width)) × \(Int(px.height)) px"
        } else { dimensions = "Unavailable" }
    }
}

struct ImagePropertiesView: View {
    let properties: ImageProperties
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(properties.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white).lineLimit(2).truncationMode(.middle)
            Divider().overlay(.white.opacity(0.14)).padding(.vertical, 1)
            ForEach([("Size", properties.dimensions), ("Created", properties.created), ("Modified", properties.modified)], id: \.0) { k, v in
                HStack(spacing: 8) {
                    Text(k).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.white.opacity(0.55)).frame(width: 52, alignment: .leading)
                    Text(v).font(.system(size: 11).monospacedDigit()).foregroundStyle(.white.opacity(0.92))
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.15), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .frame(maxWidth: 320, alignment: .trailing).padding(14).allowsHitTesting(false)
    }
}
