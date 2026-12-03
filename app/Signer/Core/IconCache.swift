import ImageIO
import UIKit

/// Loads remote icons once, shrinks them to the size they're drawn at (off
/// the main thread) and keeps them in memory. Source icons are often 1024 px
/// PNGs; decoding those at full size while scrolling is what made big lists stutter.
final class IconCache: @unchecked Sendable {
    static let shared = IconCache()

    private let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 1500
        cache.totalCostLimit = 80 * 1024 * 1024
        return cache
    }()
    private let lock = NSLock()
    private var inFlight: [NSString: Task<UIImage?, Never>] = [:]
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 150 * 1024 * 1024)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()

    private static let scale: CGFloat = 3

    private func key(_ url: URL, _ points: CGFloat) -> NSString {
        "\(Int(points))|\(url.absoluteString)" as NSString
    }

    func cached(_ url: URL?, points: CGFloat) -> UIImage? {
        guard let url else { return nil }
        return memory.object(forKey: key(url, points))
    }

    func load(_ url: URL, points: CGFloat) async -> UIImage? {
        let key = key(url, points)
        if let image = memory.object(forKey: key) { return image }

        let task: Task<UIImage?, Never> = lock.withLock {
            if let running = inFlight[key] { return running }
            let pixels = points * Self.scale
            let task = Task.detached(priority: .utility) { [session, memory] () -> UIImage? in
                guard let (data, _) = try? await session.data(from: url),
                      let image = Self.downsample(data, maxPixels: pixels) else { return nil }
                let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
                memory.setObject(image, forKey: key, cost: cost)
                return image
            }
            inFlight[key] = task
            return task
        }
        let image = await task.value
        lock.withLock { inFlight[key] = nil }
        return image
    }

    private static func downsample(_ data: Data, maxPixels: CGFloat) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let thumbOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions) else { return nil }
        return UIImage(cgImage: cgImage, scale: scale, orientation: .up)
    }
}
