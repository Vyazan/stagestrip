import AppKit
import ScreenCaptureKit

/// Keeps the last successful image for windows that later become minimized.
final class ThumbnailStore {
    private var images: [CGWindowID: NSImage] = [:]
    private var requests = Set<CGWindowID>()
    private var lastRequest: [CGWindowID: Date] = [:]
    private var withoutThumbnail = Set<CGWindowID>()
    private var liveIDs: Set<CGWindowID>?
    private var fetchingContent = false
    private static let maxCachedImages = 24
    var onChange: (() -> Void)?

    func image(for id: CGWindowID) -> NSImage? { images[id] }

    /// Drops cached thumbnails for windows that no longer exist, and caps extra off-strip entries.
    func prune(keeping live: Set<CGWindowID>, protected: Set<CGWindowID>) {
        liveIDs = live
        for id in Array(images.keys) where !live.contains(id) {
            images.removeValue(forKey: id)
        }
        for id in Array(lastRequest.keys) where !live.contains(id) {
            lastRequest.removeValue(forKey: id)
        }
        withoutThumbnail.formIntersection(live)

        // If many windows stay open across Spaces, keep parked/minimized/visible ones
        // and trim the oldest off-strip snapshots so memory stays bounded.
        if images.count > Self.maxCachedImages {
            let candidates = images.keys
                .filter { !protected.contains($0) }
                .sorted { (lastRequest[$0] ?? .distantPast) < (lastRequest[$1] ?? .distantPast) }
            for id in candidates.prefix(images.count - Self.maxCachedImages) {
                images.removeValue(forKey: id)
                lastRequest.removeValue(forKey: id)
            }
        }
    }

    func refresh(items: [WindowItem]) {
        let now = Date()
        var due: [WindowItem] = []
        var seen = Set<CGWindowID>()
        for item in items where !item.minimized && !requests.contains(item.id) && seen.insert(item.id).inserted
            && now.timeIntervalSince(lastRequest[item.id] ?? .distantPast)
                >= (withoutThumbnail.contains(item.id) ? 30 : 2) {
            due.append(item)
        }
        guard !due.isEmpty, !fetchingContent else { return }
        fetchingContent = true
        for item in due {
            requests.insert(item.id)
            lastRequest[item.id] = now
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let available: SCShareableContent
            do {
                available = try await SCShareableContent.excludingDesktopWindows(
                    false, onScreenWindowsOnly: true)
            } catch {
                self.fetchingContent = false
                for item in due { self.requests.remove(item.id) }
                return
            }
            self.fetchingContent = false
            let windowsByID = Dictionary(uniqueKeysWithValues: available.windows.map { ($0.windowID, $0) })
            for item in due {
                let id = item.id
                let ax = item.ax
                guard let window = windowsByID[id] else {
                    self.requests.remove(id)
                    continue
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.requests.remove(id) }
                    // While a window is restoring, CGWindowList already lists it, but this stays true.
                    guard !Self.isMinimized(ax) else { return }
                    do {
                        let filter = SCContentFilter(desktopIndependentWindow: window)
                        let configuration = SCStreamConfiguration()
                        // Full size: the same image fills the whole window while it flies to and from
                        // the strip, and a tile-sized one turns the text to mush there.
                        let scale = Self.backingScale(for: window.frame)
                        configuration.width = max(1, Int((window.frame.width * scale).rounded()))
                        configuration.height = max(1, Int((window.frame.height * scale).rounded()))
                        configuration.showsCursor = false
                        configuration.ignoreShadowsSingleWindow = true
                        configuration.scalesToFit = true
                        configuration.preservesAspectRatio = true
                        configuration.captureResolution = .best
                        let cgImage = try await SCScreenshotManager.captureImage(
                            contentFilter: filter, configuration: configuration)
                        // The capture shows the window warped by the minimize animation, and the
                        // minimized flag turns true only when that ends. So wait, then ask again.
                        try await Task.sleep(nanoseconds: 700_000_000)
                        guard !Self.isMinimized(ax) else { return }
                        if let liveIDs = self.liveIDs, !liveIDs.contains(id) { return }
                        // A window that hides itself from capture comes back blank: drop any earlier
                        // image, so the panel shows the framed title instead of an empty tile.
                        guard Self.hasVisibleContent(cgImage) else {
                            self.withoutThumbnail.insert(id)
                            if self.images.removeValue(forKey: id) != nil { self.onChange?() }
                            return
                        }
                        self.withoutThumbnail.remove(id)
                        let trimmed = Self.trimmingTransparentEdges(of: cgImage)
                        self.images[id] = NSImage(cgImage: trimmed,
                                                  size: NSSize(width: trimmed.width, height: trimmed.height))
                        self.onChange?()
                    } catch {
                        // Screen Recording may be denied. The panel displays the app icon and title.
                    }
                }
            }
        }
    }

    private static func backingScale(for quartzFrame: CGRect) -> CGFloat {
        let mainTop = NSScreen.screens.first?.frame.maxY ?? 0
        let center = CGPoint(x: quartzFrame.midX, y: mainTop - quartzFrame.midY)
        return NSScreen.screens.first { $0.frame.contains(center) }?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 1
    }

    private static func isMinimized(_ window: AXUIElement?) -> Bool {
        guard let window else { return false }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &value) == .success
        else { return false }
        return value as? Bool == true
    }

    /// A window can paint only part of its area. The tile takes its shape from the image, so empty
    /// margins would leave the tile's icon and caption far from the visible picture.
    static func trimmingTransparentEdges(of image: CGImage) -> CGImage {
        let scale = min(1, 256 / CGFloat(max(image.width, image.height)))
        let width = max(1, Int(CGFloat(image.width) * scale))
        let height = max(1, Int(CGFloat(image.height) * scale))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                              | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return image }

        var rowCounts = [Int](repeating: 0, count: height)
        var columnCounts = [Int](repeating: 0, count: width)
        for y in 0..<height {
            for x in 0..<width where pixels[(y * width + x) * 4 + 3] > 64 {
                rowCounts[y] += 1
                columnCounts[x] += 1
            }
        }
        // A stray pixel doesn't make a line content; rounded corners don't make one empty.
        guard let top = rowCounts.firstIndex(where: { $0 * 10 >= width }),
              let bottom = rowCounts.lastIndex(where: { $0 * 10 >= width }),
              let left = columnCounts.firstIndex(where: { $0 * 10 >= height }),
              let right = columnCounts.lastIndex(where: { $0 * 10 >= height }) else { return image }
        let keptWidth = right - left + 1, keptHeight = bottom - top + 1
        // An ordinary window keeps its exact image, which also fills it during the flight.
        guard keptWidth * 100 < width * 97 || keptHeight * 100 < height * 97 else { return image }
        let toImageX = CGFloat(image.width) / CGFloat(width)
        let toImageY = CGFloat(image.height) / CGFloat(height)
        return image.cropping(to: CGRect(x: CGFloat(left) * toImageX, y: CGFloat(top) * toImageY,
                                         width: CGFloat(keptWidth) * toImageX,
                                         height: CGFloat(keptHeight) * toImageY).integral) ?? image
    }

    private static func hasVisibleContent(_ image: CGImage) -> Bool {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: side, height: side,
                                          bitsPerComponent: 8, bytesPerRow: side * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                              | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard rendered else { return false }

        var maximum = [UInt8](repeating: 0, count: 3)
        var visiblePixels = 0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            guard pixels[offset + 3] > 8 else { continue }
            visiblePixels += 1
            for channel in 0..<3 {
                let value = pixels[offset + channel]
                maximum[channel] = max(maximum[channel], value)
            }
        }
        // A mostly transparent capture is blank too, even if a few pixels got through.
        guard visiblePixels * 2 >= side * side else { return false }
        // Only all-black counts as blank: an empty dark window is still a window to show.
        return !maximum.allSatisfy { $0 <= 12 }
    }
}
