import AppKit
import Combine
import SwiftUI

private let stripGap: CGFloat = 8

struct ThumbnailStripView: NSViewRepresentable {
    let appState: AppState
    func makeCoordinator() -> Coordinator { Coordinator(appState: appState) }
    func makeNSView(context: Context) -> NSView { context.coordinator.buildView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let appState: AppState
        private let table = NSTableView()
        private let counterLabel = NSTextField(labelWithString: "")
        private let statsLabel = NSTextField(labelWithString: "")
        private var pendingRatios: Set<URL> = []
        private var updating = false
        private var lastIndex: Int?
        private var subs: Set<AnyCancellable> = []

        init(appState: AppState) { self.appState = appState }

        func buildView() -> NSView {
            let root = StripContainerView()
            root.material = .hudWindow; root.blendingMode = .behindWindow; root.state = .active
            root.wantsLayer = true; root.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.38).cgColor
            counterLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            counterLabel.textColor = NSColor.white.withAlphaComponent(0.9); counterLabel.alignment = .center
            statsLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium); statsLabel.alignment = .center

            table.headerView = nil; table.backgroundColor = .clear; table.selectionHighlightStyle = .none
            table.focusRingType = .none; table.intercellSpacing = NSSize(width: 0, height: stripGap)
            table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle; table.autoresizingMask = [.width]
            table.usesAutomaticRowHeights = false; table.allowsEmptySelection = true
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("thumb"))
            col.minWidth = 1; col.resizingMask = .autoresizingMask
            table.addTableColumn(col); table.delegate = self; table.dataSource = self

            let scroll = NSScrollView()
            scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.scrollerStyle = .overlay; scroll.documentView = table
            root.setup(counter: counterLabel, stats: statsLabel, scroll: scroll)

            appState.$currentIndex.sink { [weak self] in self?.syncSelection(to: $0) }.store(in: &subs)
            appState.$items.sink { [weak self] _ in DispatchQueue.main.async { self?.syncAll() } }.store(in: &subs)
            appState.$decisions.sink { [weak self] _ in DispatchQueue.main.async { self?.updateHeader(); self?.refreshVisible() } }.store(in: &subs)
            appState.$cropRects.sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: self.appState.items.indices))
                    self.refreshVisible()
                }
            }.store(in: &subs)
            syncAll()
            return root
        }

        private func syncAll() {
            updating = true; table.reloadData()
            let idx = appState.items.indices.contains(appState.currentIndex) ? appState.currentIndex : nil
            if let idx { table.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false); table.scrollRowToVisible(idx) }
            else { table.deselectAll(nil) }
            lastIndex = idx; updating = false
            updateHeader(); refreshVisible()
        }

        private func syncSelection(to newIndex: Int) {
            let valid = appState.items.indices.contains(newIndex) ? newIndex : nil
            let prev = lastIndex; lastIndex = valid; updating = true
            if let valid {
                if table.selectedRow != valid { table.selectRowIndexes(IndexSet(integer: valid), byExtendingSelection: false) }
                if prev != valid { table.scrollRowToVisible(valid) }
            } else { table.deselectAll(nil) }
            updating = false; updateHeader(index: newIndex)
            if let prev, prev != valid { refreshRow(prev, current: valid) }
            if let valid { refreshRow(valid, current: valid) }
        }

        private func updateHeader(index: Int? = nil) {
            let total = appState.items.count
            counterLabel.stringValue = "\(min((index ?? appState.currentIndex) + 1, total)) / \(total)"
            let s = NSMutableAttributedString(string: "✓ \(appState.pickCount)", attributes: [.foregroundColor: NSColor.systemGreen])
            s.append(NSAttributedString(string: "   ✕ \(appState.rejectCount)", attributes: [.foregroundColor: NSColor.systemRed.withAlphaComponent(0.9)]))
            statsLabel.attributedStringValue = s
        }

        func numberOfRows(in tv: NSTableView) -> Int { appState.items.count }

        func tableView(_ tv: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard appState.items.indices.contains(row) else { return 90 }
            let item = appState.items[row], ratio = ThumbnailCache.shared.cachedAspectRatio(for: item.url)
            if ratio == nil, pendingRatios.insert(item.url).inserted {
                ThumbnailCache.shared.aspectRatio(for: item.url) { [weak self] _ in
                    guard let self else { return }
                    self.pendingRatios.remove(item.url)
                    self.table.noteHeightOfRows(withIndexesChanged: IndexSet(self.appState.items.indices.filter { self.appState.items[$0].url == item.url }))
                }
            }
            var aspect = ratio ?? 4.0 / 3.0
            if let c = appState.cropRects[item.id], c.width > 0, c.height > 0 { aspect *= c.width / c.height }
            return max(1, (tv.tableColumns.first?.width ?? 124) / aspect)
        }

        func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
            guard appState.items.indices.contains(row) else { return nil }
            let id = NSUserInterfaceItemIdentifier("thumbCell")
            let cell = tv.makeView(withIdentifier: id, owner: self) as? ThumbnailStripCell ?? ThumbnailStripCell(frame: .zero)
            cell.identifier = id; configure(cell, at: row, current: lastIndex)
            return cell
        }

        func tableViewSelectionDidChange(_ n: Notification) {
            guard !updating, appState.items.indices.contains(table.selectedRow) else { return }
            appState.jumpTo(appState.items[table.selectedRow])
        }
        func tableViewColumnDidResize(_ n: Notification) {
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: appState.items.indices))
        }

        private func refreshRow(_ row: Int, current: Int?) {
            if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ThumbnailStripCell { configure(cell, at: row, current: current) }
        }
        private func refreshVisible() {
            let r = table.rows(in: table.visibleRect)
            guard r.location != NSNotFound, r.length > 0 else { return }
            for row in r.location..<NSMaxRange(r) { refreshRow(row, current: lastIndex) }
        }
        private func configure(_ cell: ThumbnailStripCell, at row: Int, current: Int?) {
            guard appState.items.indices.contains(row) else { return }
            let item = appState.items[row]
            cell.configure(item: item, isCurrent: row == current, decision: appState.decisions[item.id],
                           cropRect: appState.cropRects[item.id]) { [weak self] in self?.appState.removeVirtualCopy(item) }
        }
    }
}

private final class StripContainerView: NSVisualEffectView {
    private var counter, stats, scroll: NSView?
    private let headerBg = NSView(), divider = NSView(), rightBorder = NSView()

    func setup(counter: NSView, stats: NSView, scroll: NSView) {
        self.counter = counter; self.stats = stats; self.scroll = scroll
        headerBg.wantsLayer = true; headerBg.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.2).cgColor
        divider.wantsLayer = true; divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.1).cgColor
        rightBorder.wantsLayer = true; rightBorder.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        for v in [headerBg, counter, stats, divider, scroll, rightBorder] { addSubview(v) }
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height, hh: CGFloat = 46
        headerBg.frame = CGRect(x: 0, y: h - hh, width: w, height: hh)
        counter?.frame = CGRect(x: 6, y: h - 22, width: w - 12, height: 15)
        stats?.frame = CGRect(x: 6, y: h - 40, width: w - 12, height: 15)
        divider.frame = CGRect(x: 0, y: h - hh, width: w, height: 0.5)
        scroll?.frame = CGRect(x: stripGap, y: stripGap, width: max(0, w - 2 * stripGap), height: max(0, h - hh - 2 * stripGap))
        rightBorder.frame = CGRect(x: w - 0.5, y: 0, width: 0.5, height: h)
    }
}

final class ThumbnailStripCell: NSTableCellView {
    private let thumb = NSImageView()
    private let decisionBadge = BadgeUI.badgeView()
    private let cropBadge = BadgeUI.badgeView(image: BadgeUI.cropIcon, symbolSize: 9)
    private lazy var deleteButton = BadgeUI.deleteButton(target: self, action: #selector(deleteTapped))
    private var itemID: UUID?, cropRect: NormalizedRect?, requestID = UUID(), onDelete: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.cornerRadius = 6; layer?.cornerCurve = .continuous; layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(white: 0.16, alpha: 1).cgColor
        thumb.imageScaling = .scaleAxesIndependently
        for v: NSView in [thumb, decisionBadge, cropBadge, deleteButton] { addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        thumb.frame = bounds
        decisionBadge.frame = CGRect(x: bounds.width - 22, y: bounds.height - 22, width: 18, height: 18)
        cropBadge.frame = CGRect(x: 4, y: 4, width: 18, height: 18)
        deleteButton.frame = CGRect(x: bounds.width - 22, y: 4, width: 18, height: 18)
    }

    func configure(item: ImageItem, isCurrent: Bool, decision: Decision?, cropRect: NormalizedRect?, onDelete: @escaping () -> Void) {
        layer?.borderColor = (isCurrent ? NSColor.controlAccentColor : NSColor.white.withAlphaComponent(0.1)).cgColor
        layer?.borderWidth = isCurrent ? 2.5 : 0.5
        thumb.alphaValue = (decision == .reject && !isCurrent) ? 0.45 : 1
        toolTip = item.displayName; decisionBadge.isHidden = decision == nil
        if let decision {
            decisionBadge.image = decision == .pick ? BadgeUI.pickIcon : BadgeUI.rejectIcon
            decisionBadge.contentTintColor = decision == .pick ? .systemGreen : .systemRed
        }
        cropBadge.isHidden = !item.isVirtualCopy; deleteButton.isHidden = !item.isVirtualCopy; self.onDelete = onDelete
        guard itemID != item.id || self.cropRect != cropRect else { return }
        itemID = item.id; self.cropRect = cropRect
        let token = UUID(); requestID = token
        if let cached = ThumbnailCache.shared.cachedThumbnail(for: item.url) { thumb.image = cached.cropped(to: cropRect); return }
        thumb.image = nil
        ThumbnailCache.shared.thumbnail(for: item.url) { [weak self] img in
            guard let self, self.requestID == token else { return }
            self.thumb.image = img?.cropped(to: cropRect)
        }
    }

    @objc private func deleteTapped() { onDelete?() }
}
