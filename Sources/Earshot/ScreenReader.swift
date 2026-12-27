import AppKit
import ScreenCaptureKit

enum ScreenReader {
    static let denied = AppError("Earshot can't see your screen yet. Allow it in System Settings › Privacy & Security › Screen & System Audio Recording, then reopen Earshot.")

    /// A picture of the display the pointer is on, without Earshot's own window, sized for Claude.
    static func capture() async throws -> Data {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else { throw denied }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let id = await MainActor.run {
            NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }?
                .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        }
        guard let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else {
            throw AppError("No display was found.")
        }
        let own = content.applications.filter { $0.processID == getpid() }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let config = SCStreamConfiguration()
        let pixels = CGSize(width: Double(display.width) * Double(filter.pointPixelScale),
                            height: Double(display.height) * Double(filter.pointPixelScale))
        let scale = min(1, 1920 / max(pixels.width, pixels.height))
        config.width = Int(pixels.width * scale)
        config.height = Int(pixels.height * scale)
        config.showsCursor = false
        return try jpeg(await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config))
    }

    static func jpeg(_ image: CGImage) throws -> Data {
        guard let d = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
            throw AppError("The screenshot could not be encoded.")
        }
        return d
    }
}
