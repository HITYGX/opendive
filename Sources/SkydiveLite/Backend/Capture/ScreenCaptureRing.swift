import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import OSLog
import ScreenCaptureKit

/// Pre-warmed background ScreenCaptureKit stream holding the latest raw frame in memory
/// and encoding JPEG lazily on read. Eliminates on-demand screenshot wait time and avoids
/// continuous idle JPEG compression.
final class ScreenCaptureRing: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate {
    static let shared = ScreenCaptureRing()
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "ScreenCaptureRing")

    private struct RawCachedFrame: Sendable {
        let image: CGImage
        let imageSize: CGSize
        let screenBounds: CGRect
        let timestamp: Date
        let target: CapturedTarget
        let jpegQuality: CGFloat
    }

    private let stateLock = NSLock()
    private let sampleQueue = DispatchQueue(label: "com.codex.SkydiveLite.captureRing", qos: .userInitiated)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var stream: SCStream?
    private var startID: UUID?
    private var paused = false
    private var frameGeneration = 0
    private var dirtyAfter: Date = .distantPast
    private var latestRaw: RawCachedFrame?
    private var testOverrideFrame: CapturedFrame?
    private var currentDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var currentBounds: CGRect = .zero
    private var currentMaxDimension: Int = 1280
    private var currentJPEGQuality: CGFloat = 0.66

    private override init() {
        super.init()
    }

    /// Starts or reconfigures low-overhead (~2 FPS) background screen capture when the assistant panel opens.
    func warmUp(settings: BackendSettings) {
        guard settings.sharedCaptureSource == "screen",
              CGPreflightScreenCaptureAccess() else {
            stop()
            return
        }

        let desiredDisplayID = ScreenCaptureService.currentActiveDisplayID()
        let profile = settings.captureQualityProfile

        let shouldRestart: Bool = stateLock.withLock {
            paused = false
            if stream != nil {
                if currentDisplayID == desiredDisplayID &&
                    currentMaxDimension == profile.maxDimension &&
                    abs(currentJPEGQuality - profile.jpegQuality) < 0.01 {
                    return false
                }
                return true
            }
            return startID == nil
        }
        guard shouldRestart else { return }

        let oldStream: SCStream? = stateLock.withLock {
            let s = stream
            stream = nil
            frameGeneration += 1
            latestRaw = nil
            return s
        }
        if let oldStream {
            Task { try? await oldStream.stopCapture() }
        }

        let id = UUID()
        let reserved = stateLock.withLock {
            guard startID == nil else { return false }
            startID = id
            return true
        }
        guard reserved else { return }

        Task {
            defer {
                self.stateLock.withLock {
                    if self.startID == id { self.startID = nil }
                }
            }
            do {
                let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let ownBundleID = Bundle.main.bundleIdentifier ?? ""
                let ownApps = shareable.applications.filter {
                    $0.processID == ProcessInfo.processInfo.processIdentifier
                        || (!ownBundleID.isEmpty && $0.bundleIdentifier == ownBundleID)
                }
                guard let display = ScreenCaptureService.selectActiveDisplay(from: shareable, ownBundleID: ownBundleID) else {
                    return
                }

                let bounds = CGDisplayBounds(display.displayID)
                let scale = min(1.0, Double(profile.maxDimension) / max(Double(bounds.width), Double(bounds.height), 1.0))

                let config = SCStreamConfiguration()
                config.width = max(1, Int((Double(bounds.width) * scale).rounded()))
                config.height = max(1, Int((Double(bounds.height) * scale).rounded()))
                config.scalesToFit = true
                config.showsCursor = false
                config.minimumFrameInterval = CMTime(value: 1, timescale: 4) // 4 FPS hot frame buffer
                config.queueDepth = 2
                config.pixelFormat = kCVPixelFormatType_32BGRA

                let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                let newStream = SCStream(filter: filter, configuration: config, delegate: self)
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
                guard self.stateLock.withLock({ self.startID == id }) else { return }
                try await newStream.startCapture()

                let accepted = self.stateLock.withLock {
                    guard self.startID == id else { return false }
                    self.stream = newStream
                    self.currentDisplayID = display.displayID
                    self.currentBounds = bounds
                    self.currentMaxDimension = profile.maxDimension
                    self.currentJPEGQuality = profile.jpegQuality
                    return true
                }
                guard accepted else {
                    try? await newStream.stopCapture()
                    return
                }
                Self.logger.info("ScreenCaptureRing warmed up (\(config.width)x\(config.height) @ 4fps)")
            } catch {
                Self.logger.warning("ScreenCaptureRing warm-up skipped: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func pause() {
        stateLock.withLock {
            paused = true
        }
    }

    func resume() {
        stateLock.withLock {
            paused = false
        }
    }

    /// Stops background capture and clears memory buffers immediately when panel closes or app quits.
    func stop() {
        stateLock.lock()
        let activeStream = stream
        stream = nil
        startID = nil
        paused = false
        frameGeneration += 1
        dirtyAfter = .distantPast
        latestRaw = nil
        testOverrideFrame = nil
        stateLock.unlock()

        if let activeStream {
            Task {
                try? await activeStream.stopCapture()
                Self.logger.info("ScreenCaptureRing stopped and buffer cleared.")
            }
        }
    }

    /// Marks cached frames captured strictly before `date` as stale while keeping the stream hot.
    func markDirty(after date: Date = Date()) {
        stateLock.withLock {
            if date > dirtyAfter {
                dirtyAfter = date
            }
            if let raw = latestRaw, raw.timestamp < dirtyAfter {
                latestRaw = nil
            }
            if let overrideFrame = testOverrideFrame, overrideFrame.timestamp < dirtyAfter {
                testOverrideFrame = nil
            }
        }
    }

    /// Clears cached frame after an action so the next turn never reads a stale pre-action screenshot.
    func invalidate() {
        stateLock.withLock {
            let now = Date()
            if now > dirtyAfter { dirtyAfter = now }
            frameGeneration += 1
            latestRaw = nil
            testOverrideFrame = nil
        }
    }

    /// Injects a frame for deterministic unit testing of display-ID cache validation.
    func setCachedFrameForTesting(_ frame: CapturedFrame?) {
        stateLock.withLock {
            testOverrideFrame = frame
            latestRaw = nil
            if frame != nil {
                dirtyAfter = .distantPast
            }
        }
    }

    /// Returns a cached frame only if it is fresh, newer than `minTimestamp`/`dirtyAfter`,
    /// and matches the currently active display/window.
    func latestFreshFrame(
        maxAge: TimeInterval = 2.5,
        expectedDisplayID: CGDirectDisplayID? = nil,
        minTimestamp: Date? = nil
    ) -> CapturedFrame? {
        let (overrideFrame, raw, dirtyBound): (CapturedFrame?, RawCachedFrame?, Date) = stateLock.withLock {
            (testOverrideFrame, latestRaw, dirtyAfter)
        }
        let effectiveMin = max(dirtyBound, minTimestamp ?? .distantPast)
        if let overrideFrame {
            guard Date().timeIntervalSince(overrideFrame.timestamp) <= maxAge else { return nil }
            guard overrideFrame.timestamp >= effectiveMin else { return nil }
            if let expectedDisplayID, overrideFrame.target.displayID != expectedDisplayID {
                return nil
            }
            return overrideFrame
        }
        guard let raw, Date().timeIntervalSince(raw.timestamp) <= maxAge else { return nil }
        guard raw.timestamp >= effectiveMin else { return nil }
        if let expectedDisplayID, raw.target.displayID != expectedDisplayID {
            return nil
        }
        // Validate that the frontmost app & window haven't switched on the same display.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ownPID,
           front.activationPolicy == .regular,
           let cachedPID = raw.target.appPID,
           front.processIdentifier != cachedPID {
            return nil
        }
        if let cachedWin = raw.target.windowNumber {
            let currentTarget = ScreenCaptureService.resolveFrontmostWindowTarget(on: raw.target.displayID)
            if let liveWin = currentTarget.windowNumber, liveWin != cachedWin {
                return nil
            }
        }
        guard let jpeg = try? ScreenCaptureService.encodeJPEG(raw.image, quality: raw.jpegQuality) else {
            return nil
        }
        return CapturedFrame(
            jpegData: jpeg,
            imageSize: raw.imageSize,
            screenBounds: raw.screenBounds,
            timestamp: raw.timestamp,
            target: raw.target
        )
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        stateLock.lock()
        guard self.stream === stream, !paused else {
            stateLock.unlock()
            return
        }
        let generation = frameGeneration
        let displayID = currentDisplayID
        let bounds = currentBounds
        let quality = currentJPEGQuality
        stateLock.unlock()

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        guard let cgImage = ciContext.createCGImage(ciImage, from: rect) else { return }

        let target = ScreenCaptureService.resolveFrontmostWindowTarget(on: displayID)
        let raw = RawCachedFrame(
            image: cgImage,
            imageSize: rect.size,
            screenBounds: bounds,
            timestamp: Date(),
            target: target,
            jpegQuality: quality
        )
        stateLock.lock()
        if self.stream === stream, frameGeneration == generation, !paused {
            latestRaw = raw
        }
        stateLock.unlock()
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Self.logger.warning("ScreenCaptureRing stream stopped externally: \(error.localizedDescription, privacy: .public)")
        stateLock.withLock {
            if self.stream === stream {
                self.stream = nil
                self.frameGeneration += 1
                self.latestRaw = nil
            }
        }
    }
}
