import AppKit
import CoreGraphics
import Foundation
import ImageIO
import OSLog
import ScreenCaptureKit
import UniformTypeIdentifiers

struct CapturedTarget: Equatable, Sendable {
    var displayID: CGDirectDisplayID
    var appPID: pid_t?
    var windowNumber: CGWindowID?
    var windowFrame: CGRect?
}

struct CapturedFrame: Sendable {
    var jpegData: Data
    var imageSize: CGSize
    /// Screen coordinate rect (CG top-left origin) covered by this frame.
    var screenBounds: CGRect
    var timestamp: Date
    var target: CapturedTarget
}

enum ScreenCaptureService {
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "ScreenCapture")

    /// Captures the current screen or target application window using ScreenCaptureKit,
    /// excluding Skydive Lite's own windows and optionally redacting password fields.
    static func capture(
        settings: BackendSettings,
        secureFieldRects: [CGRect] = []
    ) async throws -> CapturedFrame {
        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            logger.error("SCShareableContent failed: \(error.localizedDescription, privacy: .public)")
            throw AgentError.screenCapture
        }

        let ownBundleID = Bundle.main.bundleIdentifier ?? ""
        let ownApps = shareable.applications.filter {
            $0.processID == ProcessInfo.processInfo.processIdentifier
                || (!ownBundleID.isEmpty && $0.bundleIdentifier == ownBundleID)
        }

        let filter: SCContentFilter
        let sourceBounds: CGRect
        let capturedTarget: CapturedTarget

        if settings.sharedCaptureSource == "app" {
            let targetID = settings.effectiveCaptureBundleID
            let appWindows = shareable.windows.filter {
                $0.owningApplication?.bundleIdentifier == targetID &&
                $0.windowLayer == 0 &&
                $0.frame.width > 40 &&
                $0.frame.height > 40
            }
            // CGWindowList returns windows in front-to-back order.
            let windowOrder = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            let visibleWindows = Dictionary(appWindows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
            let frontWindow = windowOrder.lazy
                .compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
                .compactMap { visibleWindows[$0] }
                .first
            guard let primaryWindow = frontWindow ?? appWindows.first else {
                throw AgentError.noTargetApp
            }
            filter = SCContentFilter(desktopIndependentWindow: primaryWindow)
            sourceBounds = primaryWindow.frame
            let winCenter = CGPoint(x: primaryWindow.frame.midX, y: primaryWindow.frame.midY)
            let winDisplayID = shareable.displays.first(where: { CGDisplayBounds($0.displayID).contains(winCenter) })?.displayID ?? CGMainDisplayID()
            capturedTarget = CapturedTarget(
                displayID: winDisplayID,
                appPID: primaryWindow.owningApplication?.processID,
                windowNumber: primaryWindow.windowID,
                windowFrame: primaryWindow.frame
            )
        } else {
            guard let display = selectActiveDisplay(from: shareable, ownBundleID: ownBundleID) else {
                throw AgentError.screenCapture
            }
            filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
            sourceBounds = CGDisplayBounds(display.displayID)
            let activeApp = AccessibilityContext.resolveTargetApplication(bundleID: "")
            let windowOrder = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            let activeWin: SCWindow? = activeApp.flatMap { app in
                let pid = app.processIdentifier
                let candidates = shareable.windows.filter { win in
                    win.owningApplication?.processID == pid &&
                    win.windowLayer == 0 &&
                    win.frame.width > 80 &&
                    win.frame.height > 80 &&
                    sourceBounds.intersects(win.frame)
                }
                let byID = Dictionary(candidates.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
                return windowOrder.lazy
                    .compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
                    .compactMap { byID[$0] }
                    .first ?? candidates.first
            }
            capturedTarget = CapturedTarget(
                displayID: display.displayID,
                appPID: activeWin?.owningApplication?.processID ?? activeApp?.processIdentifier,
                windowNumber: activeWin?.windowID,
                windowFrame: activeWin?.frame
            )
        }

        let profile = settings.captureQualityProfile
        let scale = min(1.0, Double(profile.maxDimension) / max(Double(sourceBounds.width), Double(sourceBounds.height), 1.0))
        let config = SCStreamConfiguration()
        config.width = max(1, Int((Double(sourceBounds.width) * scale).rounded()))
        config.height = max(1, Int((Double(sourceBounds.height) * scale).rounded()))
        config.scalesToFit = true
        config.showsCursor = false

        var cgImage: CGImage
        do {
            cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            logger.error("SCScreenshotManager capture failed: \(error.localizedDescription, privacy: .public)")
            throw AgentError.screenCapture
        }

        if settings.maskSensitiveInfo, !secureFieldRects.isEmpty {
            cgImage = redact(rects: secureFieldRects, in: cgImage, sourceBounds: sourceBounds)
        }

        let jpeg = try encodeJPEG(cgImage, quality: profile.jpegQuality)
        logger.info("Captured frame \(cgImage.width)x\(cgImage.height), jpeg=\(jpeg.count)B, redacted=\(settings.maskSensitiveInfo ? secureFieldRects.count : 0)")
        return CapturedFrame(
            jpegData: jpeg,
            imageSize: CGSize(width: cgImage.width, height: cgImage.height),
            screenBounds: sourceBounds,
            timestamp: Date(),
            target: capturedTarget
        )
    }

    /// Synchronously resolves the current target display ID (matching frontmost non-self window or cursor)
    /// without invoking ScreenCaptureKit, used to validate cached ring frames.
    static func currentActiveDisplayID() -> CGDirectDisplayID {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for win in infoList {
                guard let layer = win[kCGWindowLayer as String] as? Int, layer == 0,
                      let pid = win[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                      let b = win[kCGWindowBounds as String] as? [String: Any],
                      let x = b["X"] as? Double, let y = b["Y"] as? Double,
                      let w = b["Width"] as? Double, w > 100,
                      let h = b["Height"] as? Double, h > 100 else { continue }
                let center = CGPoint(x: x + w / 2, y: y + h / 2)
                guard let app = NSRunningApplication(processIdentifier: pid),
                      app.activationPolicy == .regular else { continue }
                if let displayID = displayID(containing: center) {
                    return displayID
                }
                break
            }
        }
        if let cursor = CGEvent(source: nil)?.location,
           let displayID = displayID(containing: cursor) {
            return displayID
        }
        return CGMainDisplayID()
    }

    /// Resolves the top-most visible non-self application window on the specified display
    /// using CGWindowList so even cached ScreenCaptureRing frames bind to the exact app & window.
    static func resolveFrontmostWindowTarget(on displayID: CGDirectDisplayID, requiredPID: pid_t? = nil) -> CapturedTarget {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let displayBounds = CGDisplayBounds(displayID)
        if let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            let candidates: [(pid: pid_t, winID: CGWindowID, rect: CGRect, layer: Int)] = infoList.compactMap { win in
                guard let layer = win[kCGWindowLayer as String] as? Int, (0...25).contains(layer),
                      let pid = win[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                      (requiredPID == nil || pid == requiredPID),
                      let winID = win[kCGWindowNumber as String] as? CGWindowID,
                      let b = win[kCGWindowBounds as String] as? [String: Any],
                      let x = b["X"] as? Double, let y = b["Y"] as? Double,
                      let w = b["Width"] as? Double, w > 80,
                      let h = b["Height"] as? Double, h > 80 else { return nil }
                let rect = CGRect(x: x, y: y, width: w, height: h)
                let center = CGPoint(x: rect.midX, y: rect.midY)
                guard displayBounds.contains(center) else { return nil }
                if requiredPID == nil {
                    guard let app = NSRunningApplication(processIdentifier: pid),
                          app.activationPolicy == .regular else { return nil }
                }
                return (pid, winID, rect, layer)
            }

            // When no PID is explicitly required, prefer the actual frontmost regular app's
            // visible window on this display before falling back to z-order.
            if requiredPID == nil,
               let front = NSWorkspace.shared.frontmostApplication,
               front.processIdentifier != ownPID,
               front.activationPolicy == .regular,
               let frontWin = candidates.first(where: { $0.pid == front.processIdentifier }) {
                return CapturedTarget(
                    displayID: displayID,
                    appPID: frontWin.pid,
                    windowNumber: frontWin.winID,
                    windowFrame: frontWin.rect
                )
            }

            if let top = candidates.first {
                return CapturedTarget(
                    displayID: displayID,
                    appPID: top.pid,
                    windowNumber: top.winID,
                    windowFrame: top.rect
                )
            }
        }
        return CapturedTarget(displayID: displayID, appPID: nil, windowNumber: nil, windowFrame: nil)
    }

    /// Queries the current live on-screen bounds & owner PID for a specific CGWindowID.
    /// Returns nil if the window has been closed or is no longer on-screen.
    static func liveWindowInfo(for windowNumber: CGWindowID) -> (pid: pid_t, frame: CGRect)? {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for win in infoList {
            guard let id = win[kCGWindowNumber as String] as? CGWindowID, id == windowNumber,
                  let pid = win[kCGWindowOwnerPID as String] as? pid_t,
                  let b = win[kCGWindowBounds as String] as? [String: Any],
                  let x = b["X"] as? Double, let y = b["Y"] as? Double,
                  let w = b["Width"] as? Double, w > 1,
                  let h = b["Height"] as? Double, h > 1 else { continue }
            return (pid, CGRect(x: x, y: y, width: w, height: h))
        }
        return nil
    }

    private static func displayID(containing point: CGPoint) -> CGDirectDisplayID? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &displays, &count) == .success else { return nil }
        for id in displays.prefix(Int(count)) {
            if CGDisplayBounds(id).contains(point) { return id }
        }
        return nil
    }

    /// Picks the display matching `currentActiveDisplayID()` so ScreenCaptureKit and ring validation always agree.
    static func selectActiveDisplay(from shareable: SCShareableContent, ownBundleID: String) -> SCDisplay? {
        let activeID = currentActiveDisplayID()
        if let match = shareable.displays.first(where: { $0.displayID == activeID }) {
            return match
        }
        let mainDisplayID = CGMainDisplayID()
        return shareable.displays.first(where: { $0.displayID == mainDisplayID }) ?? shareable.displays.first
    }

    private static func redact(rects: [CGRect], in image: CGImage, sourceBounds: CGRect) -> CGImage {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, sourceBounds.width > 0, sourceBounds.height > 0 else {
            return image
        }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)
        let candidateSpaces = [image.colorSpace, srgb].compactMap { $0 }
        var context: CGContext?
        for space in candidateSpaces {
            if let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                context = ctx
                break
            }
        }
        guard let ctx = context else { return image }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(gray: 0.12, alpha: 0.96))

        let scaleX = CGFloat(width) / sourceBounds.width
        let scaleY = CGFloat(height) / sourceBounds.height

        for rect in rects {
            let intersection = rect.intersection(sourceBounds)
            guard !intersection.isNull, intersection.width > 1, intersection.height > 1 else { continue }
            let localX = (intersection.minX - sourceBounds.minX) * scaleX
            // Flip from top-left screen coords to CGContext bottom-left coords
            let localY = CGFloat(height) - ((intersection.maxY - sourceBounds.minY) * scaleY)
            let localW = intersection.width * scaleX
            let localH = intersection.height * scaleY
            let padded = CGRect(x: localX - 2, y: localY - 2, width: localW + 4, height: localH + 4)
            ctx.fill(padded)
        }

        return ctx.makeImage() ?? image
    }

    static func encodeJPEG(_ image: CGImage, quality: CGFloat) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw AgentError.screenCapture
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw AgentError.screenCapture
        }
        return data as Data
    }
}
