import AVFoundation
import CoreAudio
import Foundation
import OSLog

/// Streams live microphone audio as mono PCM16LE chunks at the requested sample rate
/// (16 kHz for Gemini Live, 24 kHz for OpenAI Realtime) without waiting for sentence boundaries.
final class LiveAudioCapture: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "LiveAudioCapture")

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var hasTap = false
    private var configObserver: NSObjectProtocol?
    private var generation = UUID()

    func start(
        targetSampleRate: Double,
        deviceUID: String? = nil,
        onChunk: @escaping @Sendable (Data, Bool) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        stop()
        let gen = UUID()
        lock.withLock { generation = gen }
        let preferredUID = deviceUID ?? UserDefaults.standard.string(forKey: "voiceInputDeviceID")

        AVAudioApplication.requestRecordPermission { [weak self] granted in
            guard granted else {
                DispatchQueue.main.async { onError("请允许麦克风访问。") }
                return
            }
            DispatchQueue.main.async {
                guard let self, self.lock.withLock({ self.generation == gen }) else { return }
                self.begin(targetSampleRate: targetSampleRate, deviceUID: preferredUID, generation: gen, onChunk: onChunk, onError: onError)
            }
        }
    }

    private func begin(
        targetSampleRate: Double,
        deviceUID: String?,
        generation gen: UUID,
        onChunk: @escaping @Sendable (Data, Bool) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        let input = engine.inputNode
        if let deviceUID, !deviceUID.isEmpty, deviceUID != "default" {
            applyInputDevice(uid: deviceUID, to: input)
        }

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else {
            onError("当前麦克风不可用，请检查音频输入设备。")
            return
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            onError("无法初始化实时音频采样转换器。")
            return
        }

        // Accumulate ~100ms chunks before sending over WebSocket to balance latency & framing overhead.
        let targetChunkBytes = Int(targetSampleRate * 0.10) * 2
        let accumulator = PCMChunkAccumulator(chunkBytes: max(1600, targetChunkBytes))
        let ratio = targetSampleRate / inputFormat.sampleRate

        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self, self.lock.withLock({ self.generation == gen }) else { return }
            let outCapacity = max(256, AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64)
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

            var error: NSError?
            var consumed = false
            let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, outBuffer.frameLength > 0, let channelData = outBuffer.int16ChannelData else { return }
            let byteCount = Int(outBuffer.frameLength) * MemoryLayout<Int16>.size
            let chunk = Data(bytes: channelData[0], count: byteCount)
            for packet in accumulator.append(chunk) {
                let active = Self.isVoiced(pcm16: packet)
                onChunk(packet, active)
            }
        }
        hasTap = true

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.lock.withLock({ self.generation == gen }) else { return }
            Self.logger.info("Live audio input configuration changed; stopping capture.")
            self.stop()
            onError("音频输入设备发生变化，已停止实时语音。")
        }

        engine.prepare()
        do {
            try engine.start()
            Self.logger.info("Started live PCM16 capture at \(Int(targetSampleRate)) Hz")
        } catch {
            stop()
            onError(error.localizedDescription)
        }
    }

    func stop() {
        lock.withLock { generation = UUID() }
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        if engine.isRunning {
            engine.stop()
        }
        if hasTap {
            engine.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
        engine.reset()
    }

    /// Normalized microphone energy in `0.0...1.0` for smooth live voice animations.
    static func normalizedLevel(pcm16: Data) -> Double {
        let count = pcm16.count / 2
        guard count > 0 else { return 0 }
        var sumSq: Double = 0
        var samples = 0
        pcm16.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            var i = 0
            while i < count {
                let v = Double(ptr[i]) / 32768.0
                sumSq += v * v
                samples += 1
                i += 4
            }
        }
        guard samples > 0 else { return 0 }
        let rms = sqrt(sumSq / Double(samples))
        return min(1.0, sqrt(max(0.0, rms - 0.002) * 22.0))
    }

    /// Cheap RMS energy check on mono PCM16LE (matches Freefall's `voiced()`).
    static func isVoiced(pcm16: Data, threshold: Double = 0.012) -> Bool {
        let count = pcm16.count / 2
        guard count > 0 else { return false }
        var sumSq: Double = 0
        var samples = 0
        pcm16.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            var i = 0
            while i < count {
                let v = Double(ptr[i]) / 32768.0
                sumSq += v * v
                samples += 1
                i += 4
            }
        }
        guard samples > 0 else { return false }
        return sqrt(sumSq / Double(samples)) > threshold
    }

    private func applyInputDevice(uid: String, to inputNode: AVAudioInputNode) {
        guard let deviceID = Self.audioDeviceID(forUID: uid),
              let audioUnit = inputNode.audioUnit else { return }
        var mutableID = deviceID
        _ = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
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

private final class PCMChunkAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let chunkBytes: Int
    private var buffer = Data()

    init(chunkBytes: Int) {
        self.chunkBytes = chunkBytes
    }

    func append(_ data: Data) -> [Data] {
        lock.withLock {
            buffer.append(data)
            var ready: [Data] = []
            while buffer.count >= chunkBytes {
                ready.append(buffer.prefix(chunkBytes))
                buffer.removeFirst(chunkBytes)
            }
            return ready
        }
    }
}

/// Low-latency streaming PCM16 24kHz audio output for realtime voice replies with instant barge-in flush.
final class LiveAudioOutput: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let lock = NSLock()
    private var started = false
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    func enqueuePCM16_24k(_ data: Data) {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return }
        lock.withLock {
            if !started {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: format)
                engine.prepare()
                try? engine.start()
                player.play()
                started = true
            } else if !engine.isRunning {
                try? engine.start()
                player.play()
            }
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)),
                  let dst = pcm.floatChannelData?[0] else { return }
            pcm.frameLength = AVAudioFrameCount(sampleCount)
            data.withUnsafeBytes { raw in
                let src = raw.bindMemory(to: Int16.self)
                for i in 0..<sampleCount {
                    dst[i] = Float(src[i]) / 32768.0
                }
            }
            player.scheduleBuffer(pcm, completionHandler: nil)
        }
    }

    func flush() {
        lock.withLock {
            guard started else { return }
            player.stop()
            player.reset()
            player.play()
        }
    }

    func stop() {
        lock.withLock {
            guard started else { return }
            player.stop()
            engine.stop()
            engine.detach(player)
            engine.reset()
            started = false
        }
    }
}
