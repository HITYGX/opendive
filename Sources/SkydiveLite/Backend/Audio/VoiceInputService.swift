import AVFoundation
import CoreAudio
import Foundation
import OSLog
import Speech

/// Robust macOS microphone + speech recognition service.
/// Supports selecting a specific input device by UID, guards against invalid audio formats,
/// and handles hardware route changes cleanly.
final class SpeechInput {
    static let shared = SpeechInput()
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "VoiceInput")

    private let engine = AVAudioEngine()
    private var captureGeneration = UUID()
    private var hasInputTap = false
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var currentLocaleID: String?
    private var recognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale.current)
    private var configObserver: NSObjectProtocol?

    private init() {}

    func setLocale(_ identifier: String) {
        let normalized = ["system", "auto"].contains(identifier) ? "system" : identifier
        if recognizer != nil, currentLocaleID == normalized { return }
        currentLocaleID = normalized
        let locale = normalized == "system" ? Locale.current : Locale(identifier: normalized)
        recognizer = SFSpeechRecognizer(locale: locale)
    }

    /// Pre-warms SFSpeechRecognizer XPC connection without touching the microphone hardware.
    func warmUp(localeIdentifier: String) {
        setLocale(localeIdentifier)
        _ = recognizer?.isAvailable
    }

    func start(
        deviceUID: String? = nil,
        onLevel: ((Double) -> Void)? = nil,
        onText: @escaping (String) -> Void,
        onError: @escaping (String) -> Void
    ) {
        stop()
        let generation = UUID()
        captureGeneration = generation
        let preferredUID = deviceUID ?? UserDefaults.standard.string(forKey: "voiceInputDeviceID")

        // Fast synchronous path when permissions are already granted (eliminates cold-start async race).
        if SFSpeechRecognizer.authorizationStatus() == .authorized,
           AVAudioApplication.shared.recordPermission == .granted {
            if Thread.isMainThread {
                begin(deviceUID: preferredUID, generation: generation, attempt: 0, onLevel: onLevel, onText: onText, onError: onError)
            } else {
                DispatchQueue.main.async {
                    guard self.captureGeneration == generation else { return }
                    self.begin(deviceUID: preferredUID, generation: generation, attempt: 0, onLevel: onLevel, onText: onText, onError: onError)
                }
            }
            return
        }

        SFSpeechRecognizer.requestAuthorization { [weak self] authorization in
            guard let self, authorization == .authorized else {
                DispatchQueue.main.async { onError("请在系统设置中允许语音识别。") }
                return
            }
            AVAudioApplication.requestRecordPermission { granted in
                guard granted else {
                    DispatchQueue.main.async { onError("请允许麦克风访问。") }
                    return
                }
                DispatchQueue.main.async {
                    guard self.captureGeneration == generation else { return }
                    self.begin(deviceUID: preferredUID, generation: generation, attempt: 0, onLevel: onLevel, onText: onText, onError: onError)
                }
            }
        }
    }

    private func begin(
        deviceUID: String?,
        generation: UUID,
        attempt: Int,
        onLevel: ((Double) -> Void)?,
        onText: @escaping (String) -> Void,
        onError: @escaping (String) -> Void
    ) {
        guard captureGeneration == generation else { return }
        teardownActiveCapture()

        guard let recognizer, recognizer.isAvailable else {
            onError("当前语言的语音识别不可用。")
            return
        }

        let input = engine.inputNode
        if let deviceUID, !deviceUID.isEmpty, deviceUID != "default" {
            applyInputDevice(uid: deviceUID, to: input)
        }

        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            if attempt < 2 {
                Self.logger.info("Input audio format not ready yet; retrying capture (attempt \(attempt + 1)).")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self, self.captureGeneration == generation else { return }
                    self.begin(deviceUID: deviceUID, generation: generation, attempt: attempt + 1, onLevel: onLevel, onText: onText, onError: onError)
                }
                return
            }
            Self.logger.error("Invalid input audio format: channels=\(format.channelCount) rate=\(format.sampleRate)")
            onError("当前麦克风不可用，请检查音频输入设备。")
            return
        }

        let settings = BackendSettings.current()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if settings.voiceRecognitionSource == "local", recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
            Self.logger.info("Using on-device speech recognition (model=\(settings.activeLocalSpeechModelID, privacy: .public))")
        }
        request.contextualStrings = ["Codex", "OpenDive", "新建会话", "本机", "不在项目中"]
        self.request = request

        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
            if let onLevel, let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                let count = Int(buffer.frameLength)
                var sumSq: Float = 0
                var i = 0
                var samples = 0
                while i < count {
                    let v = channel[i]
                    sumSq += v * v
                    samples += 1
                    i += 4
                }
                let rms = samples > 0 ? sqrt(Double(sumSq) / Double(samples)) : 0
                let normalized = min(1.0, sqrt(max(0.0, rms - 0.002) * 22.0))
                DispatchQueue.main.async { onLevel(normalized) }
            }
        }
        hasInputTap = true

        engine.prepare()
        do {
            try engine.start()
        } catch {
            if attempt < 2 {
                Self.logger.info("AVAudioEngine start failed on attempt \(attempt + 1); retrying: \(error.localizedDescription, privacy: .public)")
                teardownActiveCapture()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self, self.captureGeneration == generation else { return }
                    self.begin(deviceUID: deviceUID, generation: generation, attempt: attempt + 1, onLevel: onLevel, onText: onText, onError: onError)
                }
                return
            }
            stop()
            Self.logger.error("AVAudioEngine start failed: \(error.localizedDescription, privacy: .public)")
            onError(error.localizedDescription)
            return
        }

        // Observe configuration changes AFTER engine.start(), and seamlessly restart capture
        // instead of aborting (first-launch CoreAudio HAL / Bluetooth route init often posts one).
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.captureGeneration == generation else { return }
            if attempt < 3 {
                Self.logger.info("Audio engine configuration changed; seamlessly restarting capture (attempt \(attempt + 1)).")
                self.teardownActiveCapture()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    guard let self, self.captureGeneration == generation else { return }
                    self.begin(deviceUID: deviceUID, generation: generation, attempt: attempt + 1, onLevel: onLevel, onText: onText, onError: onError)
                }
            } else {
                Self.logger.info("Audio engine configuration changed repeatedly; stopping capture safely.")
                self.stop()
                onError("音频输入设备发生变化，已停止录音。")
            }
        }

        let currentRequest = request
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let failure = error?.localizedDescription
            DispatchQueue.main.async { [weak self] in
                guard let self, self.captureGeneration == generation, self.request === currentRequest else { return }
                if let text { onText(text) }
                if let failure {
                    self.stop()
                    onError(failure)
                }
            }
        }
    }

    private func teardownActiveCapture() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        if engine.isRunning {
            engine.stop()
        }
        if hasInputTap {
            engine.inputNode.removeTap(onBus: 0)
            hasInputTap = false
        }
        engine.reset()
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    func stop() {
        captureGeneration = UUID()
        teardownActiveCapture()
    }

    // MARK: - CoreAudio Device Binding

    private func applyInputDevice(uid: String, to inputNode: AVAudioInputNode) {
        guard let deviceID = Self.audioDeviceID(forUID: uid),
              let audioUnit = inputNode.audioUnit else {
            Self.logger.info("Requested input device UID not found; falling back to system default.")
            return
        }
        var mutableID = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status != noErr {
            Self.logger.warning("Failed to bind CoreAudio input device (OSStatus=\(status)); using default.")
        }
    }

    private static func audioDeviceID(forUID targetUID: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return nil }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &devices) == noErr else {
            return nil
        }

        for device in devices {
            var uidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfUID: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let status = withUnsafeMutablePointer(to: &cfUID) { ptr in
                AudioObjectGetPropertyData(device, &uidAddress, 0, nil, &uidSize, ptr)
            }
            if status == noErr, let uid = cfUID?.takeRetainedValue() as String?, uid == targetUID {
                return device
            }
        }
        return nil
    }
}
