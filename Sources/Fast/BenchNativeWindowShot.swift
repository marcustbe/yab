import AppKit
import ScreenCaptureKit
import CoreImage
import CoreMedia

extension Bench {
    /// Read in the app that owns the cursor. A different process's
    /// currentSystemCursor is deprecated and may be nil (NSCursor.h).
    /// The HID probe also checks foreground/window ownership at this point.
    static func cursorState(windowNumber: Int? = nil) -> [String: Any] {
        guard Store.testing else { return ["error": "cursor-state requires an isolated test run"] }
        func image(_ cursor: NSCursor) -> Data? {
            cursor.image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?
                .representation(using: .png, properties: [:])
        }
        let cursor = NSCursor.current
        guard let picture = image(cursor) else { return ["error": "Current app cursor has no image"] }
        let references: [(String, NSCursor)] = [("text", .iBeam), ("pointer", .pointingHand), ("arrow", .arrow)]
        let shape = references.first { reference in
            cursor.hotSpot == reference.1.hotSpot && picture == image(reference.1)
        }?.0 ?? "custom"
        // NSPopover's own isKeyWindow can differ from NSApp.keyWindow.
        // Inspect the original popup identity the HID probe is testing.
        let window: NSWindow?
        if let windowNumber { window = NSApp.window(withWindowNumber: windowNumber) }
        else { window = NSApp.keyWindow }
        let point = NSEvent.mouseLocation
        let hit = window.flatMap { window in
            window.contentView?.superview?.hitTest(window.convertPoint(fromScreen: point))
        }
        return ["cursor": shape, "image": picture.base64EncodedString(),
                "hotspot": [cursor.hotSpot.x, cursor.hotSpot.y],
                "pid": ProcessInfo.processInfo.processIdentifier,
                "foregroundPID": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0,
                "window": window?.windowNumber ?? 0, "key": window?.isKeyWindow ?? false,
                "acceptsMouseMovedEvents": window?.acceptsMouseMovedEvents ?? false,
                "position": [point.x, (NSScreen.screens.first?.frame.maxY ?? 0) - point.y],
                "hit": hit.map { String(describing: type(of: $0)) } ?? "none"]
    }

    /// The layer renderer cannot read another process's CALayerHost pixels.
    /// As in SharePicker, currentProcess supplies only our own windows and
    /// needs no Screen Recording permission. Isolated bench runs only.
    static func captureOwnWindow(_ window: NSWindow, path: String, cursor: Bool = false,
                                 answer: @escaping ([String: Any]) -> Void) {
        Task { @MainActor in
            do {
                let content = try await SCShareableContent.currentProcess
                guard let own = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
                    answer(["error": "Own window is not available for capture"])
                    return
                }
                let configuration = SCStreamConfiguration()
                configuration.width = Int(window.frame.width * window.backingScaleFactor)
                configuration.height = Int(window.frame.height * window.backingScaleFactor)
                configuration.showsCursor = cursor
                configuration.ignoreShadowsSingleWindow = true
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(desktopIndependentWindow: own), configuration: configuration)
                guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    answer(["error": "Own window capture has no PNG"])
                    return
                }
                try data.write(to: URL(fileURLWithPath: path))
                let rect = window.contentView.map { $0.convert($0.bounds, to: nil) } ?? .zero
                answer(["path": path, "backend": "ScreenCaptureKit.currentProcess", "cursor": cursor, "window": window.windowNumber,
                        "size": [window.frame.width, window.frame.height],
                        "content": [rect.minX, window.frame.height - rect.maxY, rect.width, rect.height]])
            } catch { answer(["error": String(describing: error)]) }
        }
    }
}

/// The window filmed from its own pixels, page and glass included, every
/// frame the window server composes for `seconds` (Yap's motion checks in a
/// hidden test world: screen recording of a window behind the desktop comes
/// out black, and a layer render leaves SwiftUI's hosted views and the
/// page out). `rect`, window points from the top left, films only that.
/// Isolated bench runs only.
final class BenchWinFilm: NSObject, SCStreamOutput, @unchecked Sendable {
    @MainActor private static var running: [BenchWinFilm] = []
    private let folder: URL
    private let start = CACurrentMediaTime()
    private let lock = NSLock()
    private var frames: [(Double, CGImage)] = []

    private init(folder: URL) { self.folder = folder }

    @MainActor static func film(_ window: NSWindow, seconds: Double, rect: CGRect?, path: String, answer: @escaping ([String: Any]) -> Void) {
        let film = BenchWinFilm(folder: URL(fileURLWithPath: path))
        running.append(film)
        Task { @MainActor in
            do {
                let content = try await SCShareableContent.currentProcess
                guard let own = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
                    answer(["error": "Own window is not available for capture"]); return
                }
                let scale = window.backingScaleFactor
                let configuration = SCStreamConfiguration()
                let area = rect ?? CGRect(origin: .zero, size: window.frame.size)
                if rect != nil { configuration.sourceRect = area }
                configuration.width = Int(area.width * scale)
                configuration.height = Int(area.height * scale)
                configuration.minimumFrameInterval = CMTime(value: 1, timescale: 120)
                configuration.ignoreShadowsSingleWindow = true
                configuration.showsCursor = false
                configuration.queueDepth = 8
                let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: own), configuration: configuration, delegate: nil)
                try stream.addStreamOutput(film, type: .screen, sampleHandlerQueue: DispatchQueue(label: "bench.winfilm"))
                try await stream.startCapture()
                try await Task.sleep(for: .seconds(seconds))
                try await stream.stopCapture()
                answer(film.write())
            } catch { answer(["error": String(describing: error)]) }
            running.removeAll { $0 === film }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        if let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
           let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) != .complete { return }
        let image = CIImage(cvPixelBuffer: pixels)
        let at = CACurrentMediaTime()
        guard let picture = CIContext().createCGImage(image, from: image.extent) else { return }
        lock.lock(); frames.append((at, picture)); lock.unlock()
    }

    private func write() -> [String: Any] {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        lock.lock(); let taken = frames; lock.unlock()
        var written: [[String: Any]] = []
        for (index, (at, image)) in taken.enumerated() {
            let file = folder.appendingPathComponent(String(format: "%03d.png", index))
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: file) }
            written.append(["file": file.lastPathComponent, "ms": ((at - start) * 1000).rounded()])
        }
        return ["frames": written]
    }
}
