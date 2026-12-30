import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import Speech

struct PermissionSnapshot: Equatable, Sendable {
    var accessibility: Bool
    var screenRecording: Bool
    var microphone: Bool
    var speechRecognition: Bool
}

struct PermissionService: PermissionChecking {
    static let shared = PermissionService()

    var hasAccessibility: Bool {
        AXIsProcessTrusted()
    }

    var hasScreenRecording: Bool {
        CGPreflightScreenCaptureAccess()
    }

    var hasMicrophone: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    var hasSpeechRecognition: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    func snapshot() -> PermissionSnapshot {
        PermissionSnapshot(
            accessibility: hasAccessibility,
            screenRecording: hasScreenRecording,
            microphone: hasMicrophone,
            speechRecognition: hasSpeechRecognition
        )
    }

    func verifyCapturePermission() throws {
        guard hasScreenRecording else {
            throw AgentError.screenCapture
        }
    }

    func verifyAutomationPermission() throws {
        guard hasAccessibility else {
            throw AgentError.accessibility
        }
    }
}
