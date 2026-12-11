import AppKit
import Darwin
import Foundation
import ImageIO
import Quartz

// MARK: - Fast Image Discovery (POSIX fts)

enum ImageDiscovery {
    static let supportedExtensions: Set<String> = ["jpg", "jpeg", "png", "tiff", "tif", "gif", "bmp", "webp"]
    static func isSupportedImageFile(_ url: URL) -> Bool { supportedExtensions.contains(url.pathExtension.lowercased()) }

    static func resolveImages(fromArguments paths: [String]) throws -> [ImageItem] {
        let fm = FileManager.default
        var result: [ImageItem] = []
        for rawPath in paths {
            let expanded = (rawPath as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: expanded, isDirectory: &isDir) else { throw CLIError.message("path not found: \(rawPath)") }
            if isDir.boolValue { result.append(contentsOf: try walkDirectory(expanded)) }
            else {
                let url = URL(fileURLWithPath: expanded)
                guard isSupportedImageFile(url) else { throw CLIError.message("unsupported file type: \(rawPath)") }
                result.append(ImageItem(url: url))
            }
        }
        return result
    }

    private static func hasSupportedExt(_ cPath: UnsafePointer<CChar>) -> Bool {
        guard let dot = strrchr(cPath, 46) else { return false }
        let ext = dot.advanced(by: 1)
        return strcasecmp(ext, "jpg") == 0 || strcasecmp(ext, "jpeg") == 0 || strcasecmp(ext, "png") == 0
            || strcasecmp(ext, "webp") == 0 || strcasecmp(ext, "tiff") == 0 || strcasecmp(ext, "tif") == 0
            || strcasecmp(ext, "gif") == 0 || strcasecmp(ext, "bmp") == 0
    }

    private static func walkDirectory(_ path: String) throws -> [ImageItem] {
        let cPath = strdup(path); defer { free(cPath) }
        var argv: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { throw CLIError.message("could not read directory: \(path)") }
        defer { fts_close(fts) }
        var paths: [String] = []
        while let entry = fts_read(fts) {
            let info = Int32(entry.pointee.fts_info)
            let isHidden = entry.pointee.fts_level > 0 && entry.pointee.fts_namelen > 0 && entry.pointee.fts_name == 46
            if info == FTS_D && isHidden { fts_set(fts, entry, FTS_SKIP); continue }
            if info == FTS_F && !isHidden && hasSupportedExt(entry.pointee.fts_path) {
                paths.append(String(cString: entry.pointee.fts_path))
            }
        }
        paths.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return paths.map { ImageItem(url: URL(fileURLWithPath: $0)) }
    }
}

// MARK: - Thumbnail & Preview Cache

final class ThumbnailCache {
    static let shared = ThumbnailCache(maxConcurrent: max(4, min(ProcessInfo.processInfo.activeProcessorCount, 8)))

    private final class Pending {
        let id = UUID(), url: URL, op = BlockOperation()
        var completions: [(NSImage?) -> Void]
        init(url: URL, completion: @escaping (NSImage?) -> Void) { self.url = url; completions = [completion] }
    }

    private let thumbCache = NSCache<NSString, NSImage>(), fullCache = NSCache<NSString, NSImage>()
    private let metaQueue = DispatchQueue(label: "kuller.meta", attributes: .concurrent)
    private let decodeQueue = OperationQueue()
    private var pending: [String: Pending] = [:], ratios: [URL: CGFloat] = [:]
    private let lock = NSLock(), ratioLock = NSLock()
    private let decoder: (URL, CGFloat) -> NSImage?
    private static var pixelSizes: [URL: CGSize] = [:]
    private static let sizeLock = NSLock()

    init(decoder: ((URL, CGFloat) -> NSImage?)? = nil, maxConcurrent: Int = 2) {
        self.decoder = decoder ?? Self.downsample
        decodeQueue.name = "kuller.decode"; decodeQueue.maxConcurrentOperationCount = maxConcurrent
        thumbCache.countLimit = 2000; fullCache.countLimit = 24; fullCache.totalCostLimit = 256 * 1024 * 1024
    }

    func thumbnail(for url: URL, completion: @escaping (NSImage?) -> Void) {
        load(url, maxPx: 320, key: "t:\(url.absoluteString)", cache: thumbCache, qos: .userInitiated, completion: completion)
    }
    func cachedThumbnail(for url: URL) -> NSImage? { thumbCache.object(forKey: "t:\(url.absoluteString)" as NSString) }

    func fullImage(for url: URL, maxPixelSize: CGFloat = 4096, qos: DispatchQoS = .userInitiated, completion: @escaping (NSImage?) -> Void) {
        load(url, maxPx: maxPixelSize, key: "p:\(maxPixelSize):\(url.absoluteString)", cache: fullCache, qos: qos, completion: completion)
    }
    func cachedFullImage(for url: URL, maxPixelSize: CGFloat = 4096) -> NSImage? {
        fullCache.object(forKey: "p:\(maxPixelSize):\(url.absoluteString)" as NSString)
    }

    private func load(_ url: URL, maxPx: CGFloat, key: String, cache: NSCache<NSString, NSImage>,
                      qos: DispatchQoS, completion: @escaping (NSImage?) -> Void) {
        let nsKey = key as NSString
        let opToEnqueue: BlockOperation? = lock.withLock {
            if let cached = cache.object(forKey: nsKey) { DispatchQueue.main.async { completion(cached) }; return nil }
            if let p = pending[key] {
                p.completions.append(completion)
                if qos.qosClass == .userInitiated, !p.op.isExecuting { p.op.qualityOfService = .userInitiated; p.op.queuePriority = .high }
                return nil
            }
            let p = Pending(url: url, completion: completion), reqID = p.id
            p.op.qualityOfService = qos.qosClass == .utility ? .utility : .userInitiated
            p.op.queuePriority = qos.qosClass == .utility ? .low : .high
            p.op.addExecutionBlock {
                let img = self.decoder(url, maxPx)
                let cbs: [(NSImage?) -> Void]? = self.lock.withLock {
                    guard self.pending[key]?.id == reqID else { return nil }
                    if let img { cache.setObject(img, forKey: nsKey, cost: Int(img.size.width * img.size.height) * 4) }
                    return self.pending.removeValue(forKey: key)?.completions ?? []
                }
                if let cbs { DispatchQueue.main.async { for cb in cbs { cb(img) } } }
            }
            pending[key] = p
            return p.op
        }
        if let opToEnqueue { decodeQueue.addOperation(opToEnqueue) }
    }

    func prefetch(items: [ImageItem], currentIndex: Int) {
        var urls = Set<URL>(), neighbors: [URL] = []
        if items.indices.contains(currentIndex) { urls.insert(items[currentIndex].url) }
        for idx in [currentIndex + 1, currentIndex + 2, currentIndex - 1]
            where items.indices.contains(currentIndex) && items.indices.contains(idx) && urls.insert(items[idx].url).inserted {
            neighbors.append(items[idx].url)
        }
        lock.withLock {
            for (k, p) in pending where p.op.qualityOfService == .utility && !p.op.isExecuting && !urls.contains(p.url) {
                pending.removeValue(forKey: k)?.op.cancel()
            }
        }
        for url in neighbors { fullImage(for: url, qos: .utility) { _ in } }
    }

    func cancelPrefetching() { prefetch(items: [], currentIndex: 0) }

    func aspectRatio(for url: URL, completion: @escaping (CGFloat) -> Void) {
        if let c = cachedAspectRatio(for: url) { DispatchQueue.main.async { completion(c) }; return }
        metaQueue.async {
            let s = Self.quickPixelSize(of: url)
            let r = (s.map { $0.width > 0 && $0.height > 0 ? $0.width / $0.height : 4.0 / 3.0 }) ?? (4.0 / 3.0)
            self.ratioLock.withLock { self.ratios[url] = r }
            DispatchQueue.main.async { completion(r) }
        }
    }

    func cachedAspectRatio(for url: URL) -> CGFloat? {
        if let r = ratioLock.withLock({ ratios[url] }) { return r }
        if let s = Self.sizeLock.withLock({ Self.pixelSizes[url] }), s.width > 0, s.height > 0 { return s.width / s.height }
        return nil
    }

    static func quickPixelSize(of url: URL) -> CGSize? {
        if let c = sizeLock.withLock({ pixelSizes[url] }) { return c }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? CGFloat, let h = p[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        let size = (5...8).contains(p[kCGImagePropertyOrientation] as? Int ?? 1) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        sizeLock.withLock { pixelSizes[url] = size }
        return size
    }

    static func invalidatePixelSize(for url: URL) { sizeLock.withLock { _ = pixelSizes.removeValue(forKey: url) } }

    private static func downsample(url: URL, maxPixelSize: CGFloat) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixelSize, kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

// MARK: - Parallel Full-Resolution Crop Renderer

enum CroppedImageRenderer {
    private static let queue: OperationQueue = {
        let q = OperationQueue(); q.name = "kuller.crop-render"; q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 8)); return q
    }()
    private static let lock = NSLock()
    private static var cache: [UUID: (rect: NormalizedRect, url: URL)] = [:]
    private static var inFlight: [UUID: (rect: NormalizedRect, group: DispatchGroup)] = [:]
    private static let tempDir: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("kuller-crops", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); return d
    }()

    static func prepare(items: [ImageItem], cropRects: [UUID: NormalizedRect]) {
        for item in items {
            if let r = cropRects[item.id], r != .fullImage { queue.addOperation { _ = resolveSync(item: item, rect: r) } }
        }
    }

    static func resolvedURL(for item: ImageItem, cropRects: [UUID: NormalizedRect], completion: @escaping (URL) -> Void) {
        guard let r = cropRects[item.id], r != .fullImage else { completion(item.url); return }
        queue.addOperation { let u = resolveSync(item: item, rect: r); DispatchQueue.main.async { completion(u) } }
    }

    static func resolvedURLSync(for item: ImageItem, cropRects: [UUID: NormalizedRect]) -> URL {
        guard let r = cropRects[item.id], r != .fullImage else { return item.url }
        return resolveSync(item: item, rect: r)
    }

    static func resolveURLs(for items: [ImageItem], cropRects: [UUID: NormalizedRect], completion: @escaping ([URL]) -> Void) {
        var resolved = [URL?](repeating: nil, count: items.count)
        let g = DispatchGroup()
        for (i, item) in items.enumerated() { g.enter(); resolvedURL(for: item, cropRects: cropRects) { resolved[i] = $0; g.leave() } }
        g.notify(queue: .main) { completion(resolved.compactMap { $0 }) }
    }

    static func invalidate(itemID: UUID) {
        if let rem = lock.withLock({ cache.removeValue(forKey: itemID) }) { ThumbnailCache.invalidatePixelSize(for: rem.url) }
        queue.addOperation { try? FileManager.default.removeItem(at: tempDir.appendingPathComponent(itemID.uuidString, isDirectory: true)) }
    }

    private static func resolveSync(item: ImageItem, rect: NormalizedRect) -> URL {
        while true {
            enum Act { case hit(URL), wait(DispatchGroup), run(DispatchGroup) }
            let act: Act = lock.withLock {
                if let c = cache[item.id], c.rect == rect, FileManager.default.fileExists(atPath: c.url.path) { return .hit(c.url) }
                if let r = inFlight[item.id], r.rect == rect { return .wait(r.group) }
                let g = DispatchGroup(); g.enter(); inFlight[item.id] = (rect, g); return .run(g)
            }
            switch act {
            case .hit(let url): return url
            case .wait(let g): g.wait()
            case .run(let g):
                let rendered = render(item: item, rect: rect)
                lock.withLock { if let rendered { cache[item.id] = (rect, rendered) }; inFlight.removeValue(forKey: item.id) }
                g.leave()
                return rendered ?? item.url
            }
        }
    }

    private static func render(item: ImageItem, rect: NormalizedRect) -> URL? {
        guard let src = CGImageSourceCreateWithURL(item.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(src) else { return nil }
        var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        let full: CGImage? = (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1
            ? CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
            : CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max((props[kCGImagePropertyPixelWidth] as? CGFloat) ?? 0,
                                                         (props[kCGImagePropertyPixelHeight] as? CGFloat) ?? 0, 1),
            ] as CFDictionary)
        guard let full, let cropped = full.cropping(to: CGRect(
            x: rect.x * CGFloat(full.width), y: (1 - rect.y - rect.height) * CGFloat(full.height),
            width: rect.width * CGFloat(full.width), height: rect.height * CGFloat(full.height)).integral) else { return nil }
        let dir = tempDir.appendingPathComponent(item.id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let destURL = dir.appendingPathComponent(item.displayName)
        try? FileManager.default.removeItem(at: destURL)
        ThumbnailCache.invalidatePixelSize(for: destURL)
        guard let dest = CGImageDestinationCreateWithURL(destURL as CFURL, type, 1, nil) else { return nil }
        props[kCGImagePropertyOrientation] = 1
        CGImageDestinationAddImage(dest, cropped, props as CFDictionary)
        return CGImageDestinationFinalize(dest) ? destURL : nil
    }
}

// MARK: - Quick Look

final class QuickLookController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookController()
    private var urls: [URL] = []

    func toggle(items: [ImageItem], cropRects: [UUID: NormalizedRect], startIndex: Int = 0) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible { panel.orderOut(nil); return }
        guard !items.isEmpty else { return }
        CroppedImageRenderer.resolveURLs(for: items, cropRects: cropRects) { [weak self] resolved in
            guard let self else { return }
            self.urls = resolved; panel.makeKeyAndOrderFront(nil); panel.reloadData()
            if resolved.indices.contains(startIndex) { panel.currentPreviewItemIndex = startIndex }
        }
    }

    func close() { QLPreviewPanel.shared()?.orderOut(nil) }
    var isVisible: Bool { QLPreviewPanel.shared()?.isVisible ?? false }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { urls.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { urls.indices.contains(index) ? (urls[index] as NSURL) : nil }
}
