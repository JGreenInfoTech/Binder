import AppKit
import Foundation

/// In-memory cache for decoded project images so SwiftUI view bodies never re-read from disk on every render.
@MainActor
final class ImageThumbnailCache {
    static let shared = ImageThumbnailCache()
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 120
    }

    func image(for url: URL) -> NSImage? {
        let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0
        let key = "\(url.path)#\(Int(modDate))" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let loaded = NSImage(contentsOf: url) else { return nil }
        cache.setObject(loaded, forKey: key)
        return loaded
    }
}
