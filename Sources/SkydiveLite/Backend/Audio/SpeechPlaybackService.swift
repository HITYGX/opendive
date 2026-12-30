import AVFoundation
import Foundation

/// Dedicated speech playback service for reading assistant replies aloud.
/// Caches system voices once and maps persona IDs (`aoede`, `kore`, `puck`, `charon`)
/// to the highest-quality installed macOS voice matching the reply language and persona.
@MainActor
final class SpeechPlaybackService: SpeechSynthesizing {
    static let shared = SpeechPlaybackService()
    private let synthesizer = AVSpeechSynthesizer()
    private lazy var cachedVoices: [AVSpeechSynthesisVoice] = AVSpeechSynthesisVoice.speechVoices()
    private var lastSpokenText = ""
    private var lastSpokenTime: TimeInterval = 0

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

    init() {}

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
        }
        let utterance = AVSpeechUtterance(string: trimmed)
        let normalized = min(max(settings.spokenRate, 0.0), 1.0)
        // Map default 0.5 -> AVSpeechUtteranceDefaultSpeechRate (~0.50) instead of sluggish 0.325
        var rate: Float = 0.36 + Float(normalized) * 0.28

        let voiceID = settings.spokenVoiceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let isChinese = containsCJK(trimmed)

        if let profile = Self.personaProfiles[voiceID.lowercased()] {
            if let matched = bestSystemVoice(isChinese: isChinese, preferFemale: profile.preferredFemale) {
                utterance.voice = matched
            }
            utterance.pitchMultiplier = profile.pitchMultiplier
            rate = min(max(rate + profile.rateOffset, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        } else if voiceID != "default", !voiceID.isEmpty {
            if let exact = cachedVoices.first(where: { $0.name == voiceID || $0.identifier == voiceID }) {
                utterance.voice = exact
            } else if let fallback = bestSystemVoice(isChinese: isChinese, preferFemale: true) {
                utterance.voice = fallback
            }
        } else if let bestDefault = bestSystemVoice(isChinese: isChinese, preferFemale: true) {
            utterance.voice = bestDefault
        }

        utterance.rate = rate
        utterance.volume = 1.0
        synthesizer.speak(utterance)
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    private func bestSystemVoice(isChinese: Bool, preferFemale: Bool) -> AVSpeechSynthesisVoice? {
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

    private func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
        }
    }
}
