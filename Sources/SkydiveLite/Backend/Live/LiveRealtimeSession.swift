import AppKit
import Foundation
import OSLog

/// Unified events emitted by a realtime multimodal WebSocket backend (Gemini Live / OpenAI Realtime).
enum LiveRealtimeEvent: @unchecked Sendable {
    case transcriptIn(text: String, final: Bool)
    case transcriptOut(text: String, final: Bool)
    case audioOut(Data)
    case activity(active: Bool)
    case interrupted
    case toolCall(id: String, name: String, args: [String: Any])
    case toolCancel(ids: [String])
    case turnComplete
    case error(String)
    case closed
}

struct LiveToolSpec: @unchecked Sendable {
    let name: String
    let description: String
    let parameters: [String: Any]
}

protocol LiveRealtimeBackend: AnyObject, Sendable {
    var displayName: String { get }
    var audioSampleRate: Double { get }
    var maxFPS: Double { get }

    func connect(systemPrompt: String, tools: [LiveToolSpec]) async throws
    func sendAudio(_ pcm16: Data) async throws
    func sendFrame(_ jpeg: Data) async throws
    func sendToolResult(callID: String, name: String, result: [String: Any]) async throws
    func events() -> AsyncStream<LiveRealtimeEvent>
    func close() async
}

// MARK: - Gemini Multimodal Live API (BidiGenerateContent WebSocket)

final class GeminiLiveBackend: LiveRealtimeBackend, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "GeminiLive")

    let displayName: String
    let audioSampleRate: Double = 16_000
    let maxFPS: Double = 1.0

    private let model: String
    private let apiKey: String
    private let baseURL: String
    private let speakReplies: Bool
    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    private let lock = NSLock()
    private var isClosed = false

    init(model: String, apiKey: String, baseURL: String, speakReplies: Bool) {
        self.model = Self.resolveLiveModel(model)
        self.displayName = "Gemini Live (\(self.model))"
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.speakReplies = speakReplies
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: cfg)
    }

    private static func resolveLiveModel(_ configured: String) -> String {
        let lower = configured.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("live") || lower.contains("native-audio") {
            return configured.replacingOccurrences(of: "models/", with: "")
        }
        return "gemini-2.5-flash-native-audio-preview-12-2025"
    }

    private func buildWebSocketURL() throws -> URL {
        let raw = baseURL.isEmpty ? "https://generativelanguage.googleapis.com/v1beta" : baseURL
        guard let parsed = URL(string: raw), let host = parsed.host, !host.isEmpty else {
            throw ProviderError.invalidEndpoint
        }
        let scheme = (parsed.scheme == "http" || parsed.scheme == "ws") ? "ws" : "wss"
        let portPart = parsed.port.map { ":\($0)" } ?? ""
        let pathSegments = parsed.path.split(separator: "/").map(String.init)
        let version = pathSegments.first(where: { $0.hasPrefix("v") }) ?? "v1beta"
        var comps = URLComponents(string: "\(scheme)://\(host)\(portPart)/ws/google.ai.generativelanguage.\(version).GenerativeService.BidiGenerateContent")
        comps?.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        guard let url = comps?.url else { throw ProviderError.invalidEndpoint }
        return url
    }

    func connect(systemPrompt: String, tools: [LiveToolSpec]) async throws {
        guard !apiKey.isEmpty else { throw ProviderError.missingAPIKey }
        let url = try buildWebSocketURL()
        var req = URLRequest(url: url)
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        let ws = session.webSocketTask(with: req)
        ws.maximumMessageSize = 16 * 1024 * 1024
        lock.withLock {
            socket = ws
            isClosed = false
        }
        ws.resume()

        let declarations: [[String: Any]] = tools.map { tool in
            [
                "name": tool.name,
                "description": tool.description,
                "parameters": tool.parameters
            ]
        }
        let setup: [String: Any] = [
            "setup": [
                "model": "models/\(model)",
                "generationConfig": [
                    "responseModalities": speakReplies ? ["AUDIO"] : ["TEXT"],
                    "mediaResolution": "MEDIA_RESOLUTION_LOW"
                ],
                "systemInstruction": [
                    "parts": [["text": systemPrompt]]
                ],
                "tools": [["functionDeclarations": declarations]],
                "inputAudioTranscription": [:],
                "outputAudioTranscription": [:],
                "realtimeInputConfig": [
                    "activityHandling": "START_OF_ACTIVITY_INTERRUPTS",
                    "automaticActivityDetection": [
                        "silenceDurationMs": 300
                    ]
                ],
                "contextWindowCompression": [
                    "slidingWindow": [:]
                ],
                "sessionResumption": [:]
            ]
        ]
        try await sendJSON(setup)
        Self.logger.info("Connected to Gemini Live WebSocket model=\(self.model, privacy: .public)")
    }

    func sendAudio(_ pcm16: Data) async throws {
        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcm16.base64EncodedString()
                ]
            ]
        ]
        try await sendJSON(payload)
    }

    func sendFrame(_ jpeg: Data) async throws {
        let payload: [String: Any] = [
            "realtimeInput": [
                "video": [
                    "mimeType": "image/jpeg",
                    "data": jpeg.base64EncodedString()
                ]
            ]
        ]
        try await sendJSON(payload)
    }

    func sendToolResult(callID: String, name: String, result: [String: Any]) async throws {
        let payload: [String: Any] = [
            "toolResponse": [
                "functionResponses": [
                    [
                        "id": callID,
                        "name": name,
                        "response": result
                    ]
                ]
            ]
        ]
        try await sendJSON(payload)
    }

    func events() -> AsyncStream<LiveRealtimeEvent> {
        AsyncStream { continuation in
            let reader = Task { [weak self] in
                guard let self else { continuation.finish(); return }
                while !Task.isCancelled {
                    guard let ws = self.lock.withLock({ self.isClosed ? nil : self.socket }) else { break }
                    do {
                        let msg = try await ws.receive()
                        let data: Data
                        switch msg {
                        case .string(let s): data = Data(s.utf8)
                        case .data(let d): data = d
                        @unknown default: continue
                        }
                        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                        self.parseMessage(json, yield: { continuation.yield($0) })
                    } catch {
                        if !self.lock.withLock({ self.isClosed }) {
                            continuation.yield(.error(error.localizedDescription))
                        }
                        break
                    }
                }
                continuation.yield(.closed)
                continuation.finish()
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    private func parseMessage(_ msg: [String: Any], yield: (LiveRealtimeEvent) -> Void) {
        if let err = msg["error"] as? [String: Any] {
            let text = (err["message"] as? String) ?? (err["status"] as? String) ?? "Gemini Live error"
            yield(.error(text))
            return
        }
        if let call = msg["toolCall"] as? [String: Any],
           let list = call["functionCalls"] as? [[String: Any]] {
            for fc in list {
                let id = (fc["id"] as? String) ?? UUID().uuidString
                let name = (fc["name"] as? String) ?? ""
                let args = (fc["args"] as? [String: Any]) ?? [:]
                if !name.isEmpty {
                    yield(.toolCall(id: id, name: name, args: args))
                }
            }
        }
        if let cancel = (msg["toolCallCancellation"] ?? msg["tool_call_cancellation"]) as? [String: Any],
           let ids = cancel["ids"] as? [String], !ids.isEmpty {
            yield(.toolCancel(ids: ids))
        }
        if let va = msg["voiceActivity"] as? [String: Any],
           let vaType = va["type"] as? String {
            yield(.activity(active: vaType == "ACTIVITY_START"))
        }
        if let sc = msg["serverContent"] as? [String: Any] {
            if let tx = sc["inputTranscription"] as? [String: Any],
               let text = tx["text"] as? String, !text.isEmpty {
                yield(.transcriptIn(text: text, final: (tx["finished"] as? Bool) ?? false))
            }
            if (sc["interrupted"] as? Bool) == true {
                yield(.interrupted)
            }
            if let turn = sc["modelTurn"] as? [String: Any],
               let parts = turn["parts"] as? [[String: Any]] {
                for part in parts {
                    if (part["thought"] as? Bool) == true { continue }
                    if let inline = part["inlineData"] as? [String: Any],
                       let b64 = inline["data"] as? String,
                       let audio = Data(base64Encoded: b64) {
                        yield(.audioOut(audio))
                    }
                    if let text = part["text"] as? String, !text.isEmpty {
                        yield(.transcriptOut(text: text, final: false))
                    }
                }
            }
            if let out = sc["outputTranscription"] as? [String: Any],
               let text = out["text"] as? String, !text.isEmpty {
                yield(.transcriptOut(text: text, final: (out["finished"] as? Bool) ?? false))
            }
            if (sc["turnComplete"] as? Bool) == true {
                yield(.turnComplete)
            }
        }
    }

    private func sendJSON(_ obj: [String: Any]) async throws {
        guard let ws = lock.withLock({ isClosed ? nil : socket }) else {
            throw ProviderError.network("Gemini Live WebSocket not connected")
        }
        let data = try JSONSerialization.data(withJSONObject: obj)
        guard let str = String(data: data, encoding: .utf8) else { return }
        try await ws.send(.string(str))
    }

    func close() async {
        let ws = lock.withLock { () -> URLSessionWebSocketTask? in
            isClosed = true
            let current = socket
            socket = nil
            return current
        }
        ws?.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

// MARK: - OpenAI Realtime API (WebSocket)

final class OpenAIRealtimeBackend: LiveRealtimeBackend, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "OpenAIRealtime")

    let displayName: String
    let audioSampleRate: Double = 24_000
    let maxFPS: Double = 0.5

    private let model: String
    private let apiKey: String
    private let baseURL: String
    private let speakReplies: Bool
    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    private let lock = NSLock()
    private var isClosed = false
    private var imageItemIDs: [String] = []
    private var seq = 0
    private let maxRetainedImages = 2

    init(model: String, apiKey: String, baseURL: String, speakReplies: Bool) {
        self.model = Self.resolveRealtimeModel(model)
        self.displayName = "OpenAI Realtime (\(self.model))"
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.speakReplies = speakReplies
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: cfg)
    }

    private static func resolveRealtimeModel(_ configured: String) -> String {
        let lower = configured.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("realtime") {
            return configured
        }
        return "gpt-realtime"
    }

    private func buildWebSocketURL() throws -> URL {
        let raw = baseURL.isEmpty ? "https://api.openai.com/v1" : baseURL
        guard var comps = URLComponents(string: raw) else { throw ProviderError.invalidEndpoint }
        switch comps.scheme?.lowercased() {
        case "https": comps.scheme = "wss"
        case "http": comps.scheme = "ws"
        case "wss", "ws": break
        default: throw ProviderError.invalidEndpoint
        }
        let basePath = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        comps.path = basePath.isEmpty ? "/realtime" : "/\(basePath)/realtime"
        comps.queryItems = [URLQueryItem(name: "model", value: model)]
        guard let url = comps.url else { throw ProviderError.invalidEndpoint }
        return url
    }

    func connect(systemPrompt: String, tools: [LiveToolSpec]) async throws {
        guard !apiKey.isEmpty else { throw ProviderError.missingAPIKey }
        let url = try buildWebSocketURL()
        var req = URLRequest(url: url)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        // Do not send legacy `OpenAI-Beta: realtime=v1` header when using GA `gpt-realtime` schema.
        let ws = session.webSocketTask(with: req)
        ws.maximumMessageSize = 16 * 1024 * 1024
        lock.withLock {
            socket = ws
            isClosed = false
            imageItemIDs.removeAll()
        }
        ws.resume()

        let toolPayloads: [[String: Any]] = tools.map { tool in
            [
                "type": "function",
                "name": tool.name,
                "description": tool.description,
                "parameters": tool.parameters
            ]
        }
        let update: [String: Any] = [
            "type": "session.update",
            "session": [
                "type": "realtime",
                "instructions": systemPrompt,
                "output_modalities": speakReplies ? ["audio"] : ["text"],
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": 24000],
                        "transcription": ["model": "gpt-4o-mini-transcribe"],
                        "turn_detection": [
                            "type": "server_vad",
                            "silence_duration_ms": 300,
                            "create_response": true,
                            "interrupt_response": true
                        ]
                    ]
                ],
                "tools": toolPayloads,
                "tool_choice": "auto"
            ]
        ]
        try await sendJSON(update)
        Self.logger.info("Connected to OpenAI Realtime WebSocket model=\(self.model, privacy: .public)")
    }

    func sendAudio(_ pcm16: Data) async throws {
        let payload: [String: Any] = [
            "type": "input_audio_buffer.append",
            "audio": pcm16.base64EncodedString()
        ]
        try await sendJSON(payload)
    }

    func sendFrame(_ jpeg: Data) async throws {
        let (itemID, toDelete) = lock.withLock { () -> (String, [String]) in
            seq += 1
            let id = String(format: "img_%06d", seq)
            var stale: [String] = []
            while imageItemIDs.count >= maxRetainedImages {
                stale.append(imageItemIDs.removeFirst())
            }
            imageItemIDs.append(id)
            return (id, stale)
        }
        for oldID in toDelete {
            try? await sendJSON(["type": "conversation.item.delete", "item_id": oldID])
        }
        let payload: [String: Any] = [
            "type": "conversation.item.create",
            "item": [
                "id": itemID,
                "type": "message",
                "role": "user",
                "content": [
                    [
                        "type": "input_image",
                        "image_url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
                    ]
                ]
            ]
        ]
        try await sendJSON(payload)
    }

    func sendToolResult(callID: String, name: String, result: [String: Any]) async throws {
        let outData = try JSONSerialization.data(withJSONObject: result)
        let outStr = String(data: outData, encoding: .utf8) ?? "{}"
        try await sendJSON([
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": callID,
                "output": outStr
            ]
        ])
        try await sendJSON(["type": "response.create"])
    }

    func events() -> AsyncStream<LiveRealtimeEvent> {
        AsyncStream { continuation in
            let reader = Task { [weak self] in
                guard let self else { continuation.finish(); return }
                while !Task.isCancelled {
                    guard let ws = self.lock.withLock({ self.isClosed ? nil : self.socket }) else { break }
                    do {
                        let msg = try await ws.receive()
                        let data: Data
                        switch msg {
                        case .string(let s): data = Data(s.utf8)
                        case .data(let d): data = d
                        @unknown default: continue
                        }
                        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                        self.parseEvent(json, yield: { continuation.yield($0) })
                    } catch {
                        if !self.lock.withLock({ self.isClosed }) {
                            continuation.yield(.error(error.localizedDescription))
                        }
                        break
                    }
                }
                continuation.yield(.closed)
                continuation.finish()
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    private func parseEvent(_ ev: [String: Any], yield: (LiveRealtimeEvent) -> Void) {
        let kind = (ev["type"] as? String) ?? ""
        switch kind {
        case "error":
            let err = ev["error"] as? [String: Any]
            let msg = (err?["message"] as? String) ?? "OpenAI Realtime error"
            yield(.error(msg))
        case "response.output_text.delta", "response.output_audio_transcript.delta":
            if let delta = ev["delta"] as? String, !delta.isEmpty {
                yield(.transcriptOut(text: delta, final: false))
            }
        case "response.output_audio.delta":
            if let b64 = ev["delta"] as? String, let audio = Data(base64Encoded: b64) {
                yield(.audioOut(audio))
            }
        case "conversation.item.input_audio_transcription.delta":
            if let delta = ev["delta"] as? String, !delta.isEmpty {
                yield(.transcriptIn(text: delta, final: false))
            }
        case "conversation.item.input_audio_transcription.completed":
            if let transcript = ev["transcript"] as? String, !transcript.isEmpty {
                yield(.transcriptIn(text: transcript, final: true))
            }
        case "input_audio_buffer.speech_started":
            yield(.activity(active: true))
        case "input_audio_buffer.speech_stopped":
            yield(.activity(active: false))
        case "response.function_call_arguments.done":
            let callID = (ev["call_id"] as? String) ?? UUID().uuidString
            let name = (ev["name"] as? String) ?? ""
            var args: [String: Any] = [:]
            if let rawArgs = ev["arguments"] as? String,
               let data = rawArgs.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                args = parsed
            }
            if !name.isEmpty {
                yield(.toolCall(id: callID, name: name, args: args))
            }
        case "response.done":
            let resp = ev["response"] as? [String: Any]
            if (resp?["status"] as? String) == "cancelled" {
                yield(.interrupted)
            }
            yield(.turnComplete)
        default:
            break
        }
    }

    private func sendJSON(_ obj: [String: Any]) async throws {
        guard let ws = lock.withLock({ isClosed ? nil : socket }) else {
            throw ProviderError.network("OpenAI Realtime WebSocket not connected")
        }
        let data = try JSONSerialization.data(withJSONObject: obj)
        guard let str = String(data: data, encoding: .utf8) else { return }
        try await ws.send(.string(str))
    }

    func close() async {
        let ws = lock.withLock { () -> URLSessionWebSocketTask? in
            isClosed = true
            let current = socket
            socket = nil
            return current
        }
        ws?.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

// MARK: - Live Session Coordinator (Audio Pump + Frame Pump + Event/Tool Loop)

@MainActor
final class LiveSessionCoordinator {
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "LiveSession")

    private var backend: LiveRealtimeBackend?
    private let audioCapture = LiveAudioCapture()
    private let audioOutput = LiveAudioOutput()
    private var eventTask: Task<Void, Never>?
    private var frameTask: Task<Void, Never>?
    private var audioSendTask: Task<Void, Never>?
    private var audioSendContinuation: AsyncStream<Data>.Continuation?
    private var toolTasks: [String: Task<Void, Never>] = [:]
    private var lastVoiceAt: TimeInterval = 0
    private var lastToolAt: TimeInterval = 0
    private var lastFrameDigest: Int = 0
    private var sessionTranscriptHistory: [String] = []
    private var userTranscriptBuffer = ""
    private var assistantTranscriptBuffer = ""
    private var isActive = false

    /// Returns true if the current provider supports native WebSocket realtime audio streaming.
    static func supportsRealtimeAudio(providerID: String, apiKey: String) -> Bool {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        return providerID == "gemini" || providerID == "openai"
    }

    func start(
        settings: BackendSettings,
        apiKey: String,
        onAudioLevel: @escaping @MainActor (Double) -> Void = { _ in },
        onTranscript: @escaping @MainActor (String, Bool) -> Void,
        onStatus: @escaping @MainActor (String) -> Void,
        onRunTask: @escaping @MainActor (String) -> Void,
        onStopTask: @escaping @MainActor () -> Void,
        onFallbackToSTT: @escaping @MainActor (String) -> Void
    ) {
        stop()
        let selectedBackend: LiveRealtimeBackend
        if settings.providerID == "gemini" {
            selectedBackend = GeminiLiveBackend(
                model: settings.model,
                apiKey: apiKey,
                baseURL: settings.endpoint,
                speakReplies: settings.speakReplies
            )
        } else if settings.providerID == "openai" {
            selectedBackend = OpenAIRealtimeBackend(
                model: settings.model,
                apiKey: apiKey,
                baseURL: settings.endpoint,
                speakReplies: settings.speakReplies
            )
        } else {
            onFallbackToSTT("当前服务商不支持 WebSocket 实时音频流")
            return
        }

        self.backend = selectedBackend
        self.isActive = true
        self.sessionTranscriptHistory = []
        self.userTranscriptBuffer = ""
        self.assistantTranscriptBuffer = ""
        self.lastFrameDigest = 0
        onStatus(settings.isEnglish ? "Connecting \(selectedBackend.displayName)…" : "正在连接 \(selectedBackend.displayName)…")

        let tools = Self.liveTools
        let prompt = Self.liveSystemPrompt

        eventTask = Task { @MainActor [weak self, selectedBackend] in
            guard let self else { return }
            do {
                try await selectedBackend.connect(systemPrompt: prompt, tools: tools)
                guard self.isActive else { await selectedBackend.close(); return }
                onStatus(settings.isEnglish
                    ? "Live audio streaming active (\(selectedBackend.displayName))"
                    : "实时音频流已连接（\(selectedBackend.displayName)），随时可开口或打断")

                // 1. Start serialized FIFO PCM16 microphone pump
                self.startAudioPump(
                    backend: selectedBackend,
                    onAudioLevel: onAudioLevel,
                    onFallbackToSTT: onFallbackToSTT
                )

                // 2. Start activity-paced screen frame pump (with password-field redaction)
                self.startFramePump(backend: selectedBackend, settings: settings)

                // 3. Consume realtime events (live transcripts, barge-in, audio replies, tool calls)
                var lastStreamError: String?
                for await event in selectedBackend.events() {
                    guard self.isActive else { break }
                    if case .error(let msg) = event {
                        lastStreamError = msg
                    }
                    if case .closed = event {
                        break
                    }
                    self.handleEvent(
                        event,
                        backend: selectedBackend,
                        settings: settings,
                        onTranscript: onTranscript,
                        onStatus: onStatus,
                        onRunTask: onRunTask,
                        onStopTask: onStopTask
                    )
                }
                // Post-connect WebSocket drop while still active: tear down cleanly and fall back to STT.
                if self.isActive {
                    let reason = lastStreamError ?? (settings.isEnglish ? "Live connection closed." : "实时连接已断开")
                    Self.logger.warning("Live WebSocket closed unexpectedly: \(reason, privacy: .public)")
                    self.stop()
                    onFallbackToSTT(reason)
                }
            } catch {
                guard self.isActive else { return }
                Self.logger.warning("Live WebSocket failed, falling back to local STT: \(error.localizedDescription, privacy: .public)")
                self.stop()
                onFallbackToSTT(error.localizedDescription)
            }
        }
    }

    private func startAudioPump(
        backend: LiveRealtimeBackend,
        onAudioLevel: @escaping @MainActor (Double) -> Void,
        onFallbackToSTT: @escaping @MainActor (String) -> Void
    ) {
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(10))
        self.audioSendContinuation = continuation
        self.audioSendTask = Task {
            for await pcm in stream {
                if Task.isCancelled { break }
                try? await backend.sendAudio(pcm)
            }
        }

        self.audioCapture.start(
            targetSampleRate: backend.audioSampleRate,
            onChunk: { [weak self] pcm, voiced in
                let level = LiveAudioCapture.normalizedLevel(pcm16: pcm)
                continuation.yield(pcm)
                Task { @MainActor [weak self] in
                    if voiced {
                        self?.lastVoiceAt = ProcessInfo.processInfo.systemUptime
                    }
                    onAudioLevel(level)
                }
            },
            onError: { [weak self] err in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    self.stop()
                    onFallbackToSTT(err)
                }
            }
        )
    }

    private func startFramePump(backend: LiveRealtimeBackend, settings: BackendSettings) {
        self.frameTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isActive else { break }
                let now = ProcessInfo.processInfo.systemUptime
                let busy = (now - self.lastVoiceAt) < 1.5 || (now - self.lastToolAt) < 4.0 || !self.toolTasks.isEmpty
                let gap = busy ? (1.0 / max(0.2, backend.maxFPS)) : 3.0
                let secureRects: [CGRect] = settings.maskSensitiveInfo
                    ? AccessibilityContext.secureFieldRects(bundleID: settings.effectiveCaptureBundleID)
                    : []
                if let frame = try? await ScreenCaptureService.capture(settings: settings, secureFieldRects: secureRects) {
                    let digest = Self.quickDigest(frame.jpegData)
                    if digest != self.lastFrameDigest {
                        self.lastFrameDigest = digest
                        try? await backend.sendFrame(frame.jpegData)
                    }
                }
                try? await Task.sleep(for: .milliseconds(Int(gap * 1000)))
            }
        }
    }

    private func handleEvent(
        _ event: LiveRealtimeEvent,
        backend: LiveRealtimeBackend,
        settings: BackendSettings,
        onTranscript: @escaping @MainActor (String, Bool) -> Void,
        onStatus: @escaping @MainActor (String) -> Void,
        onRunTask: @escaping @MainActor (String) -> Void,
        onStopTask: @escaping @MainActor () -> Void
    ) {
        switch event {
        case .activity(let active):
            if active {
                let prev = userTranscriptBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !prev.isEmpty {
                    sessionTranscriptHistory.append(prev)
                }
                userTranscriptBuffer = ""
                audioOutput.flush()
                // Server VAD detected user speaking: immediately interrupt running tool/task (barge-in)
                cancelAllToolTasks()
                onStopTask()
            }
        case .interrupted:
            audioOutput.flush()
            cancelAllToolTasks()
            onStopTask()
        case .transcriptIn(let text, let final):
            if final {
                if !userTranscriptBuffer.isEmpty && !text.hasPrefix(userTranscriptBuffer) && text.count < userTranscriptBuffer.count {
                    userTranscriptBuffer += text
                } else {
                    userTranscriptBuffer = text
                }
            } else {
                userTranscriptBuffer += text
            }
            let current = userTranscriptBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            let combined = (sessionTranscriptHistory + (current.isEmpty ? [] : [current])).joined(separator: "\n")
            if !combined.isEmpty {
                onTranscript(combined, final)
            }
        case .transcriptOut(let text, let final):
            if final {
                if !text.isEmpty && !assistantTranscriptBuffer.isEmpty && text.hasPrefix(assistantTranscriptBuffer) {
                    assistantTranscriptBuffer = text
                } else {
                    assistantTranscriptBuffer += text
                }
            } else {
                assistantTranscriptBuffer += text
            }
            let trimmed = assistantTranscriptBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                onStatus(trimmed)
            }
            if final {
                assistantTranscriptBuffer = ""
            }
        case .audioOut(let pcm):
            if settings.speakReplies {
                audioOutput.enqueuePCM16_24k(pcm)
            }
        case .toolCancel(let ids):
            for id in ids {
                toolTasks[id]?.cancel()
                toolTasks.removeValue(forKey: id)
            }
            onStopTask()
        case .toolCall(let id, let name, let args):
            lastToolAt = ProcessInfo.processInfo.systemUptime
            let t = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.toolTasks.removeValue(forKey: id) }
                let result = await self.executeTool(
                    name: name,
                    args: args,
                    settings: settings,
                    onStatus: onStatus,
                    onRunTask: onRunTask,
                    onStopTask: onStopTask
                )
                self.lastToolAt = ProcessInfo.processInfo.systemUptime
                try? await backend.sendToolResult(callID: id, name: name, result: result)
            }
            toolTasks[id] = t
        case .error(let msg):
            onStatus(settings.isEnglish ? "Live stream warning: \(msg)" : "实时音频流提示：\(msg)")
        case .turnComplete:
            assistantTranscriptBuffer = ""
        case .closed:
            break
        }
    }

    private func executeTool(
        name: String,
        args: [String: Any],
        settings: BackendSettings,
        onStatus: @escaping @MainActor (String) -> Void,
        onRunTask: @escaping @MainActor (String) -> Void,
        onStopTask: @escaping @MainActor () -> Void
    ) async -> [String: Any] {
        switch name {
        case "stop_task":
            onStopTask()
            return ["ok": true, "status": "stopped"]

        case "say":
            let text = (args["text"] as? String) ?? ""
            if !text.isEmpty { onStatus(text) }
            return ["ok": true]

        case "run_task":
            let instruction = ((args["instruction"] as? String) ?? userTranscriptBuffer)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !instruction.isEmpty else {
                return ["ok": false, "error": "empty instruction"]
            }
            onRunTask(instruction)
            return ["ok": true, "status": "delegated", "instruction": instruction]

        case "quick_action":
            let kindRaw = (args["type"] as? String) ?? ""
            let value = args["value"] as? String
            let target = args["target"] as? String
            let x = (args["x"] as? NSNumber)?.doubleValue
            let y = (args["y"] as? NSNumber)?.doubleValue
            let deltaY = (args["delta_y"] as? NSNumber)?.doubleValue

            let kind: ActionKind
            switch kindRaw.lowercased() {
            case "open_app": kind = .openApp
            case "click": kind = .click
            case "double_click": kind = .doubleClick
            case "right_click": kind = .rightClick
            case "type": kind = .type
            case "key": kind = .key
            case "hotkey": kind = .hotkey
            case "scroll": kind = .scroll
            default:
                return ["ok": false, "error": "unsupported quick_action type: \(kindRaw)"]
            }

            let action = PlannedAction(kind: kind, target: target, value: value, x: x, y: y, deltaY: deltaY)
            if case .block(let reason) = SafetyPolicy.evaluate(action, settings: settings) {
                return ["ok": false, "error": "blocked: \(reason)"]
            }
            if case .requireConfirmation(let reason, _) = SafetyPolicy.evaluate(action, settings: settings) {
                // Delegate confirmation-requiring actions to full TaskSession so user gets confirmation UI.
                onRunTask(userTranscriptBuffer.isEmpty ? (target ?? value ?? kindRaw) : userTranscriptBuffer)
                return ["ok": true, "status": "delegated_for_confirmation", "reason": reason]
            }
            do {
                let bounds = CGDisplayBounds(ScreenCaptureService.currentActiveDisplayID())
                let monitor = UserTakeoverMonitor(enabled: settings.pauseWhenPointerMoves)
                AssistantShortcuts.shared.suspendPanelForExecution()
                DesktopBuddyOverlay.shared.suspendForExecution()
                defer {
                    DesktopBuddyOverlay.shared.restoreAfterExecution()
                    AssistantShortcuts.shared.restorePanelAfterExecution()
                    monitor.stop()
                }
                monitor.start()
                try await ActionExecutor.perform(action, screenBounds: bounds, capturedTarget: nil, settings: settings, takeoverMonitor: monitor)
                return ["ok": true]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }

        default:
            return ["ok": false, "error": "unknown tool: \(name)"]
        }
    }

    private func cancelAllToolTasks() {
        for (_, t) in toolTasks { t.cancel() }
        toolTasks.removeAll()
    }

    func stop() {
        isActive = false
        audioSendContinuation?.finish()
        audioSendContinuation = nil
        audioSendTask?.cancel()
        audioSendTask = nil
        audioCapture.stop()
        audioOutput.stop()
        frameTask?.cancel()
        frameTask = nil
        eventTask?.cancel()
        eventTask = nil
        cancelAllToolTasks()
        assistantTranscriptBuffer = ""
        let current = backend
        backend = nil
        if let current {
            Task { await current.close() }
        }
    }

    private static func quickDigest(_ data: Data) -> Int {
        var h = data.count
        let step = max(1, data.count / 64)
        var i = 0
        while i < data.count {
            h = h &* 31 &+ Int(data[i])
            i += step
        }
        return h
    }

    private static let liveSystemPrompt = """
    You are OpenDive, a real-time voice and screen macOS assistant.
    You hear the user live as an audio stream and see their Mac screen continuously.
    Act as soon as the user's intent is clear; keep spoken or text replies very brief (a few words).
    Tools:
    - `run_task(instruction)`: Delegate any multi-step GUI task or UI interaction that needs precise element grounding (opening apps, clicking buttons, filling forms, sending messages) to the background desktop automation planner.
    - `stop_task()`: Immediately stop the currently running desktop task whenever the user says stop, cancel, pause, or changes their mind.
    - `quick_action(type, target, value, x, y, delta_y)`: Execute an immediate single step (`open_app`, `hotkey`, `key`, `scroll`, `type`, `click` with normalized 0..1 x,y) when no multi-step planning is needed.
    - `say(text)`: Display a short status message on screen.
    If the user interrupts you or corrects a task mid-execution, call `stop_task` first and then follow the new instruction.
    """

    private static let liveTools: [LiveToolSpec] = [
        LiveToolSpec(
            name: "run_task",
            description: "Run or delegate a macOS GUI automation task to the visual planner.",
            parameters: [
                "type": "object",
                "properties": [
                    "instruction": ["type": "string", "description": "Clear natural-language task instruction from the user."]
                ],
                "required": ["instruction"]
            ]
        ),
        LiveToolSpec(
            name: "stop_task",
            description: "Immediately stop or pause the currently running macOS automation task.",
            parameters: [
                "type": "object",
                "properties": [:]
            ]
        ),
        LiveToolSpec(
            name: "quick_action",
            description: "Execute a single immediate desktop action (scroll, key, hotkey, type, open_app, or click at normalized 0..1 x,y).",
            parameters: [
                "type": "object",
                "properties": [
                    "type": ["type": "string", "enum": ["open_app", "click", "double_click", "right_click", "type", "key", "hotkey", "scroll"]],
                    "target": ["type": "string"],
                    "value": ["type": "string"],
                    "x": ["type": "number"],
                    "y": ["type": "number"],
                    "delta_y": ["type": "number"]
                ],
                "required": ["type"]
            ]
        ),
        LiveToolSpec(
            name: "say",
            description: "Show a brief status or answer text to the user.",
            parameters: [
                "type": "object",
                "properties": [
                    "text": ["type": "string"]
                ],
                "required": ["text"]
            ]
        )
    ]
}
