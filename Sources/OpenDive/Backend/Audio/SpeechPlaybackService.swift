import AVFoundation
import Foundation

/// Dedicated speech playback service for reading assistant replies and per-step narration aloud.
/// Selects the highest-quality natural installed macOS voice matching the reply language and persona,
/// and keeps queued step narration bounded so audio never lags far behind execution.
@MainActor
final class SpeechPlaybackService: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate {
    static let shared = SpeechPlaybackService()
    private let synthesizer = AVSpeechSynthesizer()
    private var cachedVoices: [AVSpeechSynthesisVoice] = []
    private var lastSpokenText = ""
    private var lastSpokenTime: TimeInterval = 0
    private var queuedUtteranceCount = 0

    private static let noveltyVoiceNames: Set<String> = [
        "grandma", "grandpa", "rocko", "reed", "eddy", "flo", "sandy", "shelley",
        "bells", "bubbles", "cellos", "trinoids", "zarvox", "whisper", "bahh",
        "albert", "bad news", "good news", "jester", "organ", "superstar", "wobble"
    ]

    private struct PersonaProfile {
        let preferredFemale: Bool
        let pitchMultiplier: Float
        let rateOffset: Float
    }

    private static let personaProfiles: [String: PersonaProfile] = [
        "aoede": PersonaProfile(preferredFemale: true, pitchMultiplier: 1.04, rateOffset: 0.0),
        "kore": PersonaProfile(preferredFemale: true, pitchMultiplier: 0.98, rateOffset: 0.03),
        "puck": PersonaProfile(preferredFemale: false, pitchMultiplier: 1.06, rateOffset: 0.04),
        "charon": PersonaProfile(preferredFemale: false, pitchMultiplier: 0.90, rateOffset: -0.03)
    ]

    var isSpeaking: Bool {
        synthesizer.isSpeaking || queuedUtteranceCount > 0
    }

    override init() {
        super.init()
        synthesizer.delegate = self
        cachedVoices = AVSpeechSynthesisVoice.speechVoices()
    }

    func speak(_ text: String?, settings: BackendSettings, interrupt: Bool = true) {
        guard settings.speakReplies,
              let raw = text else {
            return
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let now = ProcessInfo.processInfo.systemUptime
        if trimmed == lastSpokenText && (now - lastSpokenTime) < 1.2 {
            return
        }
        lastSpokenText = trimmed
        lastSpokenTime = now

        if interrupt {
            stop()
            lastSpokenText = trimmed
            lastSpokenTime = now
        } else if queuedUtteranceCount >= 2 {
            // Bound queued narration so rapid steps never fall many seconds behind execution.
            synthesizer.stopSpeaking(at: .immediate)
            queuedUtteranceCount = 0
        }

        let utterance = AVSpeechUtterance(string: trimmed)
        let normalized = min(max(settings.spokenRate, 0.0), 1.0)
        // Map default 0.5 -> AVSpeechUtteranceDefaultSpeechRate (~0.50)
        var rate: Float = 0.36 + Float(normalized) * 0.28

        let voiceID = settings.spokenVoiceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let isChinese = isPredominantlyChinese(trimmed)

        if let profile = Self.personaProfiles[voiceID.lowercased()] {
            if let matched = bestSystemVoice(isChinese: isChinese, preferFemale: profile.preferredFemale) {
                utterance.voice = matched
            }
            utterance.pitchMultiplier = profile.pitchMultiplier
            rate = min(max(rate + profile.rateOffset, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        } else if voiceID != "default", !voiceID.isEmpty {
            if let exact = findVoice(matching: voiceID) {
                utterance.voice = exact
            } else if let fallback = bestSystemVoice(isChinese: isChinese, preferFemale: true) {
                utterance.voice = fallback
            }
        } else if let bestDefault = bestSystemVoice(isChinese: isChinese, preferFemale: true) {
            utterance.voice = bestDefault
        }

        utterance.rate = rate
        utterance.volume = 1.0
        queuedUtteranceCount += 1
        synthesizer.speak(utterance)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        queuedUtteranceCount = 0
        lastSpokenText = ""
        lastSpokenTime = 0
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.queuedUtteranceCount = max(0, self.queuedUtteranceCount - 1)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.queuedUtteranceCount = max(0, self.queuedUtteranceCount - 1)
        }
    }

    private func findVoice(matching voiceID: String) -> AVSpeechSynthesisVoice? {
        if let exact = cachedVoices.first(where: { $0.name == voiceID || $0.identifier == voiceID }) {
            return exact
        }
        // Refresh dynamically in case a new voice was installed at runtime.
        cachedVoices = AVSpeechSynthesisVoice.speechVoices()
        return cachedVoices.first(where: { $0.name == voiceID || $0.identifier == voiceID })
    }

    private func bestSystemVoice(isChinese: Bool, preferFemale: Bool) -> AVSpeechSynthesisVoice? {
        if cachedVoices.isEmpty {
            cachedVoices = AVSpeechSynthesisVoice.speechVoices()
        }
        let langPrefix = isChinese ? "zh" : "en"
        let exactLocale = isChinese ? "zh-cn" : "en-us"
        let candidates = cachedVoices.filter { $0.language.lowercased().hasPrefix(langPrefix) }
        guard !candidates.isEmpty else { return nil }

        let targetGender: AVSpeechSynthesisVoiceGender = preferFemale ? .female : .male
        func score(_ voice: AVSpeechSynthesisVoice) -> Int {
            var s = 0
            let nameLower = voice.name.lowercased()
            let baseName = nameLower
                .split(whereSeparator: { $0 == "(" || $0 == "（" })
                .first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? nameLower
            if !Self.noveltyVoiceNames.contains(baseName) && !Self.noveltyVoiceNames.contains(nameLower) {
                s += 1000
            }
            let langLower = voice.language.lowercased().replacingOccurrences(of: "_", with: "-")
            if langLower == exactLocale {
                s += 100
            }
            if voice.gender == targetGender {
                s += 20
            }
            s += qualityRank(voice.quality)
            return s
        }

        return candidates.max { score($0) < score($1) }
    }

    private func qualityRank(_ quality: AVSpeechSynthesisVoiceQuality) -> Int {
        switch quality {
        case .premium: return 3
        case .enhanced: return 2
        default: return 1
        }
    }

    private func isPredominantlyChinese(_ text: String) -> Bool {
        var cjk = 0
        var latin = 0
        for scalar in text.unicodeScalars {
            if (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value) {
                cjk += 1
            } else if scalar.isASCII && ((scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)) {
                latin += 1
            }
        }
        guard cjk > 0 else { return false }
        return cjk >= 2 || cjk * 2 >= latin
    }
}
