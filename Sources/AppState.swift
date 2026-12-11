import Combine
import Foundation

final class CanvasTransform: ObservableObject {
    @Published var imageSize: CGSize?
    @Published var offset: CGSize = .zero
    func reset() { if imageSize != nil { imageSize = nil }; if offset != .zero { offset = .zero } }
}

final class AppState: ObservableObject {
    @Published var items: [ImageItem] { didSet { itemsVersion &+= 1; invalidatePartition() } }
    @Published var decisions: [UUID: Decision] = [:] { didSet { decisionsVersion &+= 1; invalidatePartition() } }
    @Published var currentIndex = 0
    @Published var phase: AppPhase = .culling { didSet { if phase == .review { hasReachedReview = true } } }
    @Published var isCropping = false
    @Published var cropRects: [UUID: NormalizedRect] = [:] { didSet { cropsVersion &+= 1 } }

    let transform = CanvasTransform()
    var onExitCropWindow: () -> Void = {}
    private(set) var hasReachedReview = false
    private(set) var itemsVersion = 0, decisionsVersion = 0, cropsVersion = 0, pickCount = 0, rejectCount = 0
    private var cachedPicks: [ImageItem]?
    private var cachedRejects: [ImageItem]?

    var exitCode: Int32 { hasReachedReview ? 0 : 2 }

    init(items: [ImageItem]) { self.items = items }
    var currentItem: ImageItem? { items.indices.contains(currentIndex) ? items[currentIndex] : nil }
    var picks: [ImageItem] { cachedPicks ?? { let l = items.filter { decisions[$0.id] == .pick }; cachedPicks = l; return l }() }
    var rejects: [ImageItem] { cachedRejects ?? { let l = items.filter { decisions[$0.id] != .pick }; cachedRejects = l; return l }() }

    private func invalidatePartition() {
        cachedPicks = nil; cachedRejects = nil
        var p = 0, r = 0
        for d in decisions.values { if d == .pick { p += 1 } else { r += 1 } }
        pickCount = p; rejectCount = r
    }

    func decide(_ item: ImageItem, _ decision: Decision) {
        let wasUndecided = decisions[item.id] == nil
        decisions[item.id] = decision
        advance()
        if wasUndecided, !item.isVirtualCopy, decisions.count == items.count { phase = .review }
    }

    func advance() { if currentIndex < items.count - 1 { currentIndex += 1 } }
    func goToPrevious() { if currentIndex > 0 { currentIndex -= 1 } }
    func goToNext() { advance() }
    func jumpTo(_ item: ImageItem) { if let i = items.firstIndex(of: item) { currentIndex = i } }
    func returnToCulling() { phase = .culling }

    func submit() {
        var d = decisions; for item in items where d[item.id] == nil { d[item.id] = .reject }
        decisions = d; phase = .review
    }

    func setDecision(ids: [UUID], to decision: Decision) {
        var d = decisions; for id in ids { d[id] = decision }; decisions = d
    }

    @discardableResult
    func insertVirtualCopy(of original: ImageItem, cropRect: NormalizedRect) -> ImageItem {
        let count = items.reduce(0) { $0 + ($1.url == original.url && $1.isVirtualCopy ? 1 : 0) }
        let copy = ImageItem(url: original.url, isVirtualCopy: true, copyIndex: count + 1)
        items.insert(copy, at: (items.firstIndex(of: original) ?? items.count - 1) + 1)
        cropRects[copy.id] = cropRect
        return copy
    }

    func removeVirtualCopy(_ item: ImageItem) {
        guard item.isVirtualCopy, let i = items.firstIndex(of: item) else { return }
        items.remove(at: i); decisions[item.id] = nil; cropRects[item.id] = nil
        CroppedImageRenderer.invalidate(itemID: item.id)
        if currentIndex > i { currentIndex -= 1 }
        else if currentIndex >= items.count { currentIndex = max(0, items.count - 1) }
    }

    func jsonSummaryData() -> Data? {
        struct Entry: Encodable {
            let path, name: String
            let isVirtualCopy: Bool
            let sourcePath: String?
            let crop: NormalizedRect?
        }
        struct Counts: Encodable { let total, picked, rejected, undecided: Int }
        struct Summary: Encodable {
            let completed: Bool
            let counts: Counts
            let picks, rejects, undecided: [Entry]
        }
        func makeEntry(_ item: ImageItem) -> Entry {
            let crop = cropRects[item.id]
            let resolved = item.isVirtualCopy ? CroppedImageRenderer.resolvedURLSync(for: item, cropRects: cropRects) : item.url
            return Entry(path: resolved.path, name: item.displayName, isVirtualCopy: item.isVirtualCopy,
                         sourcePath: item.isVirtualCopy ? item.url.path : nil, crop: item.isVirtualCopy ? crop : nil)
        }
        var picked: [Entry] = [], rejected: [Entry] = [], pending: [Entry] = []
        for item in items {
            switch decisions[item.id] {
            case .pick: picked.append(makeEntry(item))
            case .reject: rejected.append(makeEntry(item))
            case nil: pending.append(makeEntry(item))
            }
        }
        let summary = Summary(
            completed: hasReachedReview,
            counts: Counts(total: items.count, picked: picked.count, rejected: rejected.count, undecided: pending.count),
            picks: picked, rejects: rejected, undecided: pending
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(summary)
    }
}
