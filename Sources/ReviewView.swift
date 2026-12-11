import AppKit
import SwiftUI

enum ReviewColumnKind {
    case picks, rejects
    var decision: Decision { self == .picks ? .pick : .reject }
}

final class DraggableImageReference: NSObject, NSPasteboardWriting {
    static let itemIDType = NSPasteboard.PasteboardType("com.kuller.image-item-id")
    let item: ImageItem
    let cropRects: [UUID: NormalizedRect]
    init(item: ImageItem, cropRects: [UUID: NormalizedRect]) { self.item = item; self.cropRects = cropRects }
    func writableTypes(for pb: NSPasteboard) -> [NSPasteboard.PasteboardType] { [.fileURL, Self.itemIDType] }
    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == .fileURL {
            return (CroppedImageRenderer.resolvedURLSync(for: item, cropRects: cropRects) as NSURL).pasteboardPropertyList(forType: .fileURL)
        }
        return type == Self.itemIDType ? item.id.uuidString : nil
    }
}

enum ImageGridMetrics {
    static let itemSize = NSSize(width: 156, height: 136), spacing: CGFloat = 14, inset: CGFloat = 16
    static let minimumColumnWidth = itemSize.width + inset * 2 + 16
}

private extension NSUserInterfaceItemIdentifier { static let thumbnailItem = NSUserInterfaceItemIdentifier("ThumbnailItem") }

private final class ThumbnailTileBox: NSView {
    let tile = NSView(), thumb = NSImageView(), label = NSTextField(labelWithString: "")
    let cropBadge = BadgeUI.badgeView(image: BadgeUI.cropIcon, radius: 8, symbolSize: 9)
    var deleteBtn: NSButton!

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height, tileH: CGFloat = 112
        tile.frame = CGRect(x: 0, y: h - tileH, width: w, height: tileH)
        thumb.frame = tile.bounds.insetBy(dx: 5, dy: 5)
        cropBadge.frame = CGRect(x: 5, y: 5, width: 16, height: 16)
        deleteBtn.frame = CGRect(x: w - 23, y: 5, width: 18, height: 18)
        label.frame = CGRect(x: 2, y: max(0, h - tileH - 22), width: max(0, w - 4), height: 16)
    }
}

final class ThumbnailCollectionViewItem: NSCollectionViewItem {
    private let box = ThumbnailTileBox()
    private var requestID = UUID()
    private var onDelete: (() -> Void)?

    override func loadView() {
        box.wantsLayer = true
        box.tile.wantsLayer = true; box.tile.layer?.cornerRadius = 8; box.tile.layer?.cornerCurve = .continuous; box.tile.layer?.masksToBounds = true
        box.thumb.imageScaling = .scaleProportionallyUpOrDown
        box.label.font = .systemFont(ofSize: 11); box.label.lineBreakMode = .byTruncatingMiddle; box.label.alignment = .center
        box.cropBadge.isHidden = true
        box.deleteBtn = BadgeUI.deleteButton(target: self, action: #selector(deleteTapped)); box.deleteBtn.isHidden = true
        for v: NSView in [box.thumb, box.cropBadge, box.deleteBtn] { box.tile.addSubview(v) }
        box.addSubview(box.tile); box.addSubview(box.label)
        view = box; imageView = box.thumb; textField = box.label
        updateSelection()
    }

    override var isSelected: Bool { didSet { updateSelection() } }

    private func updateSelection() {
        box.tile.layer?.borderWidth = isSelected ? 2 : 0.5
        box.tile.layer?.borderColor = (isSelected ? NSColor.controlAccentColor : NSColor.white.withAlphaComponent(0.1)).cgColor
        box.tile.layer?.backgroundColor = (isSelected ? NSColor.controlAccentColor.withAlphaComponent(0.24) : NSColor.white.withAlphaComponent(0.05)).cgColor
        box.label.textColor = isSelected ? .labelColor : .secondaryLabelColor
    }

    func configure(with item: ImageItem, cropRect: NormalizedRect?, onDelete: @escaping () -> Void) {
        box.label.stringValue = item.displayName; self.onDelete = onDelete
        box.cropBadge.isHidden = !item.isVirtualCopy; box.deleteBtn.isHidden = !item.isVirtualCopy
        let token = UUID(); requestID = token
        if let cached = ThumbnailCache.shared.cachedThumbnail(for: item.url) { box.thumb.image = cached.cropped(to: cropRect); return }
        box.thumb.image = nil
        ThumbnailCache.shared.thumbnail(for: item.url) { [weak self] img in
            guard let self, self.requestID == token else { return }
            self.box.thumb.image = img?.cropped(to: cropRect)
        }
    }

    @objc private func deleteTapped() { onDelete?() }
}

final class ReviewCollectionView: NSCollectionView {
    var onFocus: () -> Void = {}
    var onOpen: (IndexPath) -> Void = { _ in }
    override func becomeFirstResponder() -> Bool { let ok = super.becomeFirstResponder(); if ok { onFocus() }; return ok }
    override func mouseDown(with e: NSEvent) {
        onFocus()
        if e.clickCount == 2, let ip = indexPathForItem(at: convert(e.locationInWindow, from: nil)) { onOpen(ip); return }
        super.mouseDown(with: e)
    }
}

final class ImageGridCoordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
    let kind: ReviewColumnKind
    var items: [ImageItem] = [], cropRects: [UUID: NormalizedRect] = [:]
    var onFocus: () -> Void = {}, onSelectionChanged: (Set<UUID>) -> Void = { _ in }
    var onDropReclassify: ([UUID]) -> Void = { _ in }, onDeleteVirtualCopy: (ImageItem) -> Void = { _ in }
    var onOpen: (ImageItem) -> Void = { _ in }, onDropHighlight: (Bool) -> Void = { _ in }
    weak var collectionView: NSCollectionView?
    private(set) var selectedIDs: Set<UUID> = []
    var lastVersion = (-1, -1, -1)

    init(kind: ReviewColumnKind) { self.kind = kind }
    func numberOfSections(in cv: NSCollectionView) -> Int { 1 }
    func collectionView(_ cv: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ cv: NSCollectionView, itemForRepresentedObjectAt ip: IndexPath) -> NSCollectionViewItem {
        let cell = cv.makeItem(withIdentifier: .thumbnailItem, for: ip) as! ThumbnailCollectionViewItem
        let item = items[ip.item]
        cell.configure(with: item, cropRect: cropRects[item.id]) { [weak self] in self?.onDeleteVirtualCopy(item) }
        return cell
    }

    func collectionView(_ cv: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>) -> Bool { true }
    func collectionView(_ cv: NSCollectionView, pasteboardWriterForItemAt ip: IndexPath) -> NSPasteboardWriting? {
        items.indices.contains(ip.item) ? DraggableImageReference(item: items[ip.item], cropRects: cropRects) : nil
    }
    func collectionView(_ cv: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { reportSelection(cv) }
    func collectionView(_ cv: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { reportSelection(cv) }
    private func reportSelection(_ cv: NSCollectionView) {
        let ids = Set(cv.selectionIndexPaths.compactMap { items.indices.contains($0.item) ? items[$0.item].id : nil })
        selectedIDs = ids; onSelectionChanged(ids)
    }

    func collectionView(_ cv: NSCollectionView, validateDrop info: NSDraggingInfo,
                        proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        dropOperation.pointee = .on; onDropHighlight(true); return .move
    }
    func collectionView(_ cv: NSCollectionView, draggingSession s: NSDraggingSession, endedAt pt: NSPoint, dragOperation op: NSDragOperation) { onDropHighlight(false) }
    func collectionView(_ cv: NSCollectionView, acceptDrop info: NSDraggingInfo, indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        onDropHighlight(false)
        var ids: [UUID] = []
        info.enumerateDraggingItems(options: [], for: cv, classes: [NSPasteboardItem.self], searchOptions: [:]) { d, _, _ in
            if let s = (d.item as? NSPasteboardItem)?.string(forType: DraggableImageReference.itemIDType), let id = UUID(uuidString: s) { ids.append(id) }
        }
        guard !ids.isEmpty else { return false }; onDropReclassify(ids); return true
    }
}

struct ImageGridView: NSViewRepresentable {
    let coordinator: ImageGridCoordinator
    let items: [ImageItem]
    var cropRects: [UUID: NormalizedRect] = [:]
    var version = (0, 0, 0)

    func makeCoordinator() -> ImageGridCoordinator { coordinator }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = ImageGridMetrics.itemSize; layout.minimumInteritemSpacing = ImageGridMetrics.spacing
        layout.minimumLineSpacing = ImageGridMetrics.spacing
        layout.sectionInset = NSEdgeInsets(top: 4, left: ImageGridMetrics.inset, bottom: ImageGridMetrics.inset, right: ImageGridMetrics.inset)

        let cv = ReviewCollectionView()
        cv.onFocus = { [weak c = context.coordinator] in c?.onFocus() }
        cv.onOpen = { [weak c = context.coordinator] ip in if let c, c.items.indices.contains(ip.item) { c.onOpen(c.items[ip.item]) } }
        cv.collectionViewLayout = layout; cv.isSelectable = true; cv.allowsMultipleSelection = true; cv.backgroundColors = [.clear]
        cv.register(ThumbnailCollectionViewItem.self, forItemWithIdentifier: .thumbnailItem)
        cv.dataSource = context.coordinator; cv.delegate = context.coordinator
        cv.registerForDraggedTypes([DraggableImageReference.itemIDType])
        cv.setDraggingSourceOperationMask(.copy, forLocal: false); cv.setDraggingSourceOperationMask(.move, forLocal: true)
        cv.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.backgroundColor = .clear
        scroll.contentView.drawsBackground = false; scroll.documentView = cv
        NSLayoutConstraint.activate([
            cv.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor), cv.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            cv.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), cv.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor),
        ])
        context.coordinator.collectionView = cv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        guard c.lastVersion != version else { return }
        c.lastVersion = version; c.items = items; c.cropRects = cropRects
        guard let cv = c.collectionView else { return }
        let prev = c.selectedIDs
        cv.reloadData()
        cv.selectionIndexPaths = Set(items.enumerated().compactMap { prev.contains($1.id) ? IndexPath(item: $0, section: 0) : nil })
    }
}

struct ReviewView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var prefs = AppPreferences.shared
    @State private var pickCoord = ImageGridCoordinator(kind: .picks)
    @State private var rejectCoord = ImageGridCoordinator(kind: .rejects)
    @State private var selections: [ReviewColumnKind: Set<UUID>] = [:]
    @State private var focused: ReviewColumnKind?
    @State private var dropTarget: ReviewColumnKind?
    @State private var keyMonitor: KeyMonitor?
    @State private var copyFeedback: String?

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            HStack(spacing: 0) {
                column("Picks", "checkmark.circle.fill", .green, appState.picks, pickCoord, "Nothing picked")
                Rectangle().fill(.white.opacity(0.1)).frame(width: 1)
                column("Rejects", "xmark.circle.fill", .red, appState.rejects, rejectCoord, "Nothing rejected")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { VisualEffectBackground().overlay(Color.black.opacity(0.78)) }
        .onAppear {
            wire(pickCoord); wire(rejectCoord)
            keyMonitor = KeyMonitor { handleKeyDown($0) }
            focused = .picks
            DispatchQueue.main.async { if let cv = pickCoord.collectionView { cv.window?.makeFirstResponder(cv) } }
        }
        .onDisappear { keyMonitor?.stop(); keyMonitor = nil; QuickLookController.shared.close() }
    }

    private var toolbar: some View {
        let selCount = focused.map { selections[$0]?.count ?? 0 } ?? 0
        return HStack(spacing: 12) {
            Button { appState.returnToCulling() } label: {
                Label("Back to Culling", systemImage: "chevron.left").font(.system(size: 12, weight: .medium))
            }.buttonStyle(.accessoryBar)
            if selCount > 0 {
                Button { copySelection() } label: {
                    Label("Copy \(selCount)", systemImage: "doc.on.doc").font(.system(size: 11.5, weight: .medium).monospacedDigit())
                }.buttonStyle(.accessoryBar)
            }
            Spacer(minLength: 12)
            if let feedback = copyFeedback {
                Label(feedback, systemImage: "checkmark.circle.fill").font(.caption.weight(.medium)).foregroundStyle(.green)
                    .padding(.horizontal, 9).padding(.vertical, 3).background(Color.green.opacity(0.14), in: Capsule())
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
            Text("\(prefs.hint(.openImage)) culls · \(prefs.hint(.pick))/\(prefs.hint(.reject)) move · \(prefs.hint(.preview)) previews · \(prefs.hint(.copy)) copies")
                .font(.caption).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16).padding(.vertical, 9).background(Color.white.opacity(0.04))
        .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.1)).frame(height: 1) }
        .animation(.easeInOut(duration: 0.16), value: copyFeedback)
    }

    private func column(_ title: String, _ icon: String, _ tint: Color, _ items: [ImageItem],
                        _ coord: ImageGridCoordinator, _ empty: String) -> some View {
        let isFocused = focused == coord.kind
        let ver = (appState.itemsVersion, appState.decisionsVersion, appState.cropsVersion)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(tint)
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(isFocused ? .primary : .secondary)
                Text("\(items.count)").font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 7).padding(.vertical, 2).background(Capsule().fill(Color.white.opacity(isFocused ? 0.16 : 0.09)))
                Spacer()
                if isFocused { Circle().fill(Color.accentColor).frame(width: 6, height: 6) }
            }
            .padding(.horizontal, 16).padding(.vertical, 10).background(Color.white.opacity(isFocused ? 0.04 : 0))
            .contentShape(Rectangle())
            .onTapGesture { focused = coord.kind; if let cv = coord.collectionView { cv.window?.makeFirstResponder(cv) } }

            ImageGridView(coordinator: coord, items: items, cropRects: appState.cropRects, version: ver).overlay {
                if items.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.on.rectangle.angled").font(.system(size: 26, weight: .light))
                        Text(empty).font(.callout)
                    }.foregroundStyle(.tertiary).allowsHitTesting(false)
                }
            }
        }
        .overlay(Rectangle().strokeBorder(Color.accentColor.opacity(dropTarget == coord.kind ? 0.7 : 0), lineWidth: 2).allowsHitTesting(false))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func wire(_ coord: ImageGridCoordinator) {
        let kind = coord.kind
        coord.onOpen = { appState.jumpTo($0); appState.returnToCulling() }
        coord.onFocus = { focused = kind }
        coord.onSelectionChanged = { ids in
            let newly = ids.subtracting(selections[kind] ?? [])
            selections[kind] = ids; focused = kind
            let src = kind == .picks ? appState.picks : appState.rejects
            CroppedImageRenderer.prepare(items: src.filter { newly.contains($0.id) }, cropRects: appState.cropRects)
        }
        coord.onDropReclassify = { appState.setDecision(ids: $0, to: kind.decision) }
        coord.onDeleteVirtualCopy = { appState.removeVirtualCopy($0) }
        coord.onDropHighlight = { dropTarget = $0 ? kind : (dropTarget == kind ? nil : dropTarget) }
    }

    private func handleKeyDown(_ e: NSEvent) -> Bool {
        if handleGlobalShortcuts(e, appState: appState) { return true }
        if prefs.matches(.openImage, e) { guard let item = selectedItems().first else { return false }; appState.jumpTo(item); appState.returnToCulling(); return true }
        if prefs.matches(.copy, e) { copySelection(); return true }
        if prefs.matches(.selectAll, e) { (focused == .picks ? pickCoord : (focused == .rejects ? rejectCoord : nil))?.collectionView?.selectAll(nil); return true }
        if prefs.matches(.pick, e) { moveSelection(to: .pick); return true }
        if prefs.matches(.reject, e) { moveSelection(to: .reject); return true }
        if prefs.matches(.preview, e) { previewSelection(); return true }
        return false
    }

    private func previewSelection() {
        let sel = selectedItems(); guard !sel.isEmpty else { return }
        let all = focused == .picks ? appState.picks : (focused == .rejects ? appState.rejects : [])
        if sel.count == 1, let idx = all.firstIndex(of: sel[0]) { QuickLookController.shared.toggle(items: all, cropRects: appState.cropRects, startIndex: idx) }
        else { QuickLookController.shared.toggle(items: sel, cropRects: appState.cropRects) }
    }

    private func selectedItems() -> [ImageItem] {
        guard let focused, let ids = selections[focused] else { return [] }
        return (focused == .picks ? appState.picks : appState.rejects).filter { ids.contains($0.id) }
    }

    private func moveSelection(to decision: Decision) {
        guard let focused, let ids = selections[focused], !ids.isEmpty else { return }
        appState.setDecision(ids: Array(ids), to: decision); selections[focused] = []
    }

    private func copySelection() {
        let items = selectedItems(); guard !items.isEmpty else { return }
        CroppedImageRenderer.resolveURLs(for: items, cropRects: appState.cropRects) { urls in
            FilePasteboard.copy(urls: urls); copyFeedback = "Copied \(urls.count) file\(urls.count == 1 ? "" : "s")"
        }
    }
}
