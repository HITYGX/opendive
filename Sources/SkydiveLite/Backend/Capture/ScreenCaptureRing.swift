import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import OSLog
import ScreenCaptureKit

/// Pre-warmed background ScreenCaptureKit stream holding the latest compressed frame in memory
/// (inspired by Freefall's `capture/ring.py`). Eliminates on-demand screenshot wait time.
final class ScreenCaptureRing: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate {
    static let shared = ScreenCaptureRing()
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "ScreenCaptureRing")

    private let stateLock = NSLock()
    private let sampleQueue = DispatchQueue(label: "com.codex.SkydiveLite.captureRing", qos: .userInitiated)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var stream: SCStream?
    private var startID: UUID?
    private var frameGeneration = 0
    private var latestFrame: CapturedFrame?
    private var currentDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var currentBounds: CGRect = .zero
    private var currentJPEGQuality: CGFloat = 0.65

    private override init() {
        super.init()
    }

    /// Starts low-overhead (~2 FPS) background screen capture when the assistant panel opens.
    func warmUp(settings: BackendSettings) {
        guard settings.sharedCaptureSource == "screen",
              CGPreflightScreenCaptureAccess() else { return }

        let id = UUID()
        let reserved = stateLock.withLock {
            guard stream == nil, startID == nil else { return false }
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
                let profile = settings.captureQualityProfile
                let scale = min(1.0, Double(profile.maxDimension) / max(Double(bounds.width), Double(bounds.height), 1.0))

                let config = SCStreamConfiguration()
                config.width = max(1, Int((Double(bounds.width) * scale).rounded()))
                config.height = max(1, Int((Double(bounds.height) * scale).rounded()))
                config.scalesToFit = true
                config.showsCursor = false
                config.minimumFrameInterval = CMTime(value: 1, timescale: 2) // 2 FPS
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
                    self.currentJPEGQuality = profile.jpegQuality
                    return true
                }
                guard accepted else {
                    try? await newStream.stopCapture()
                    return
                }
                Self.logger.info("ScreenCaptureRing warmed up (\(config.width)x\(config.height) @ 2fps)")
            } catch {
                Self.logger.warning("ScreenCaptureRing warm-up skipped: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Stops background capture and clears memory buffers immediately when panel closes or app quits.
    func stop() {
        stateLock.lock()
        let activeStream = stream
        stream = nil
        startID = nil
        frameGeneration += 1
        latestFrame = nil
        stateLock.unlock()

        if let activeStream {
            Task {
                try? await activeStream.stopCapture()
                Self.logger.info("ScreenCaptureRing stopped and buffer cleared.")
            }
        }
    }

    /// Clears cached frame after an action so the next turn never reads a stale pre-action screenshot.
    func invalidate() {
        stateLock.withLock {
            frameGeneration += 1
            latestFrame = nil
        }
    }

    /// Injects a frame for deterministic unit testing of display-ID cache validation.
    func setCachedFrameForTesting(_ frame: CapturedFrame?) {
        stateLock.withLock {
            latestFrame = frame
        }
    }

    /// Returns a cached frame only if it is fresh AND matches the currently active display.
    func latestFreshFrame(maxAge: TimeInterval = 2.5, expectedDisplayID: CGDirectDisplayID? = nil) -> CapturedFrame? {
        stateLock.lock()
        let frame = latestFrame
        stateLock.unlock()
        guard let frame, Date().timeIntervalSince(frame.timestamp) <= maxAge else { return nil }
        if let expectedDisplayID, frame.target.displayID != expectedDisplayID {
            return nil
        }
        return frame
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        stateLock.lock()
        guard self.stream === stream else {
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

        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) else { return }

        let target = ScreenCaptureService.resolveFrontmostWindowTarget(on: displayID)
        let frame = CapturedFrame(
            jpegData: jpeg,
            imageSize: rect.size,
            screenBounds: bounds,
            timestamp: Date(),
            target: target
        )
        stateLock.lock()
        if self.stream === stream, frameGeneration == generation { latestFrame = frame }
        stateLock.unlock()
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Self.logger.warning("ScreenCaptureRing stream stopped externally: \(error.localizedDescription, privacy: .public)")
        stateLock.withLock {
            if self.stream === stream {
                self.stream = nil
                self.frameGeneration += 1
                self.latestFrame = nil
            }
        }
    }
}
