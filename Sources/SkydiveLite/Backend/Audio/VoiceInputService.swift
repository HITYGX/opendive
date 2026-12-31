import AVFoundation
import CoreAudio
import Foundation
import OSLog
import Speech

/// Shared CoreAudio input device lookup & binding helper.
/// Supports resetting back to `kAudioHardwarePropertyDefaultInputDevice` when UID is `"default"`.
enum CoreAudioInputDevice {
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "CoreAudioInput")

    @discardableResult
    static func apply(deviceUID: String?, to inputNode: AVAudioInputNode) -> OSStatus {
        guard let audioUnit = inputNode.audioUnit else { return -1 }
        let targetID: AudioDeviceID?
        let trimmed = deviceUID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty || trimmed == "default" {
            targetID = defaultInputDeviceID()
        } else {
            targetID = audioDeviceID(forUID: trimmed) ?? defaultInputDeviceID()
        }
        guard let id = targetID else { return -1 }
        var mutableID = id
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status != noErr {
            logger.warning("Failed to bind CoreAudio input device (OSStatus=\(status))")
        }
        return status
    }

    static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != 0 else {
            return nil
        }
        return deviceID
    }

    static func audioDeviceID(forUID targetUID: String) -> AudioDeviceID? {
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
            guard hasInputChannels(device) else { continue }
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

    private static func hasInputChannels(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else {
            return false
        }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.contains(where: { $0.mNumberChannels > 0 })
    }
}

/// Robust macOS microphone + speech recognition service.
/// Supports selecting a specific input device by UID (including reverting to system default),
/// guards against invalid audio formats, and handles hardware route changes cleanly.
final class SpeechInput: @unchecked Sendable {
    static let shared = SpeechInput()
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "VoiceInput")

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var captureGeneration = UUID()
    private var hasInputTap = false
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var currentLocaleID: String?
    private var recognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale.current)
    private var configObserver: NSObjectProtocol?
    private var retryCount = 0

    private init() {}

    func setLocale(_ identifier: String) {
        let normalized = ["system", "auto"].contains(identifier) ? "system" : identifier
        lock.withLock {
            if recognizer != nil, currentLocaleID == normalized { return }
            currentLocaleID = normalized
            let locale = normalized == "system" ? Locale.current : Locale(identifier: normalized)
            recognizer = SFSpeechRecognizer(locale: locale)
        }
    }

    /// Pre-warms SFSpeechRecognizer XPC connection without touching the microphone hardware.
    func warmUp(localeIdentifier: String) {
        setLocale(localeIdentifier)
        _ = lock.withLock { recognizer }?.isAvailable
    }

    func start(
        deviceUID: String? = nil,
        onLevel: ((Double) -> Void)? = nil,
        onText: @escaping (String) -> Void,
        onError: @escaping (String) -> Void
    ) {
        stop()
        let generation = UUID()
        lock.withLock {
            captureGeneration = generation
            retryCount = 0
        }
        let preferredUID = deviceUID ?? UserDefaults.standard.string(forKey: "voiceInputDeviceID")

        // Fast synchronous path when permissions are already granted (eliminates cold-start async race).
        if SFSpeechRecognizer.authorizationStatus() == .authorized,
           AVAudioApplication.shared.recordPermission == .granted {
            if Thread.isMainThread {
                begin(deviceUID: preferredUID, generation: generation, onLevel: onLevel, onText: onText, onError: onError)
            } else {
                DispatchQueue.main.async {
                    guard self.lock.withLock({ self.captureGeneration == generation }) else { return }
                    self.begin(deviceUID: preferredUID, generation: generation, onLevel: onLevel, onText: onText, onError: onError)
                }
            }
            return
        }

        SFSpeechRecognizer.requestAuthorization { [weak self] authorization in
            guard let self else { return }
            guard self.lock.withLock({ self.captureGeneration == generation }) else { return }
            guard authorization == .authorized else {
                DispatchQueue.main.async { onError("请在系统设置中允许语音识别。") }
                return
            }
            AVAudioApplication.requestRecordPermission { [weak self] granted in
                guard let self else { return }
                guard self.lock.withLock({ self.captureGeneration == generation }) else { return }
                guard granted else {
                    DispatchQueue.main.async { onError("请允许麦克风访问。") }
                    return
                }
                DispatchQueue.main.async {
                    guard self.lock.withLock({ self.captureGeneration == generation }) else { return }
                    self.begin(deviceUID: preferredUID, generation: generation, onLevel: onLevel, onText: onText, onError: onError)
                }
            }
        }
    }

    private func begin(
        deviceUID: String?,
        generation: UUID,
        onLevel: ((Double) -> Void)?,
        onText: @escaping (String) -> Void,
        onError: @escaping (String) -> Void
    ) {
        guard lock.withLock({ captureGeneration == generation }) else { return }
        teardownActiveCapture()

        guard let recognizer = lock.withLock({ self.recognizer }), recognizer.isAvailable else {
            onError("当前语言的语音识别不可用。")
            return
        }

        let input = engine.inputNode
        CoreAudioInputDevice.apply(deviceUID: deviceUID, to: input)

        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            let attempt = lock.withLock { () -> Int in
                retryCount += 1
                return retryCount
            }
            if attempt <= 2 {
                Self.logger.info("Input audio format not ready yet; retrying capture (attempt \(attempt)).")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self, self.lock.withLock({ self.captureGeneration == generation }) else { return }
                    self.begin(deviceUID: deviceUID, generation: generation, onLevel: onLevel, onText: onText, onError: onError)
                }
                return
            }
            Self.logger.error("Invalid input audio format: channels=\(format.channelCount) rate=\(format.sampleRate)")
            onError("当前麦克风不可用，请检查音频输入设备。")
            return
        }

        let settings = BackendSettings.current()
        if settings.voiceRecognitionSource == "local", !recognizer.supportsOnDeviceRecognition {
            onError(settings.isEnglish
                ? "On-device speech recognition is unavailable for this language."
                : "当前语言不支持离线本地语音识别，请切换为云端识别或更换识别语言。")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if settings.voiceRecognitionSource == "local", recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
            Self.logger.info("Using on-device speech recognition (model=\(settings.activeLocalSpeechModelID, privacy: .public))")
        }
        request.contextualStrings = ["Codex", "OpenDive", "新建会话", "本机", "不在项目中"]
        lock.withLock { self.request = request }

        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request.append(buffer)
            if let self, let onLevel, let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                guard self.lock.withLock({ self.captureGeneration == generation }) else { return }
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
                DispatchQueue.main.async {
                    guard self.lock.withLock({ self.captureGeneration == generation }) else { return }
                    onLevel(normalized)
                }
            }
        }
        lock.withLock { hasInputTap = true }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            let attempt = lock.withLock { () -> Int in
                retryCount += 1
                return retryCount
            }
            if attempt <= 2 {
                Self.logger.info("AVAudioEngine start failed on attempt \(attempt); retrying: \(error.localizedDescription, privacy: .public)")
                teardownActiveCapture()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self, self.lock.withLock({ self.captureGeneration == generation }) else { return }
                    self.begin(deviceUID: deviceUID, generation: generation, onLevel: onLevel, onText: onText, onError: onError)
                }
                return
            }
            stop()
            Self.logger.error("AVAudioEngine start failed: \(error.localizedDescription, privacy: .public)")
            onError(error.localizedDescription)
            return
        }

        // Observe configuration changes AFTER engine.start(), and seamlessly restart capture.
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.lock.withLock({ self.captureGeneration == generation }) else { return }
            let attempt = self.lock.withLock { () -> Int in
                self.retryCount += 1
                return self.retryCount
            }
            if attempt <= 3 {
                Self.logger.info("Audio engine configuration changed; seamlessly restarting capture (attempt \(attempt)).")
                self.teardownActiveCapture()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    guard let self, self.lock.withLock({ self.captureGeneration == generation }) else { return }
                    self.begin(deviceUID: deviceUID, generation: generation, onLevel: onLevel, onText: onText, onError: onError)
                }
            } else {
                Self.logger.info("Audio engine configuration changed repeatedly; stopping capture safely.")
                self.stop()
                onError("音频输入设备发生变化，已停止录音。")
            }
        }
        lock.withLock { configObserver = observer }

        let currentRequest = request
        let recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failure = error?.localizedDescription
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let matches = self.lock.withLock { self.captureGeneration == generation && self.request === currentRequest }
                guard matches else { return }
                if let text {
                    self.lock.withLock { self.retryCount = 0 }
                    onText(text)
                }
                if let failure {
                    self.stop()
                    onError(failure)
                } else if isFinal {
                    self.stop()
                }
            }
        }
        lock.withLock { task = recognitionTask }
    }

    private func teardownActiveCapture() {
        let (observer, hadTap, req, tsk) = lock.withLock { () -> (NSObjectProtocol?, Bool, SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?) in
            let o = configObserver
            let h = hasInputTap
            let r = request
            let t = task
            configObserver = nil
            hasInputTap = false
            request = nil
            task = nil
            return (o, h, r, t)
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if engine.isRunning {
            engine.stop()
        }
        if hadTap {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.reset()
        req?.endAudio()
        tsk?.cancel()
    }

    func stop() {
        lock.withLock { captureGeneration = UUID() }
        teardownActiveCapture()
    }
}
