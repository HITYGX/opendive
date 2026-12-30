import AppKit
import AVFoundation
@MainActor
final class VoicePreviewPlayer: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let shared = VoicePreviewPlayer()
    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var activeUtterance: AVSpeechUtterance?
    private var onStateChange: ((Bool) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func stop() {
        activeUtterance = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if let player = audioPlayer, player.isPlaying {
            player.stop()
        }
        audioPlayer = nil
        let cb = onStateChange
        onStateChange = nil
        cb?(false)
    }

    func preview(engine: String, voiceKey: String, rateValue: Double, sampleText: String, isEnglish: Bool, onStateChange: @escaping (Bool) -> Void) {
        stop()
        self.onStateChange = onStateChange

        // Play bundled high-quality neural voice sample MP3 if available
        let langSuffix = isEnglish ? "en" : "zh"
        let sampleName = "\(voiceKey)_\(langSuffix)"
        if let url = Bundle.main.url(forResource: sampleName, withExtension: "mp3", subdirectory: "VoiceSamples") {
            do {
                let player = try AVAudioPlayer(contentsOf: url)
                player.delegate = self
                player.enableRate = true
                player.rate = Float(0.80 + min(max(rateValue, 0), 1) * 0.45)
                self.audioPlayer = player
                onStateChange(true)
                player.play()
                return
            } catch {}
        }

        // Fallback to macOS built-in synthesizer
        let utterance = AVSpeechUtterance(string: sampleText)
        utterance.rate = Float(0.42 + min(max(rateValue, 0), 1) * 0.20)
        utterance.voice = AVSpeechSynthesisVoice(language: isEnglish ? "en-US" : "zh-CN")
        self.activeUtterance = utterance
        onStateChange(true)
        synthesizer.speak(utterance)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.audioPlayer === player else { return }
            self.audioPlayer = nil
            self.onStateChange?(false)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            self.onStateChange?(false)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            self.onStateChange?(false)
        }
    }
}

