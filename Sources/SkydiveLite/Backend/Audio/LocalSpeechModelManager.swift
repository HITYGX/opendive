import Foundation
import OSLog

/// Disk-backed manager for local speech model files (aligned with Freefall's `audio/local_speech.py` layout).
/// Verifies actual files on disk, reuses Freefall's local model directory if present,
/// and streams real HuggingFace downloads to `.part` temp files before atomic commit.
enum LocalSpeechModelManager {
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "LocalSpeechModels")

    struct Spec: Sendable {
        let id: String
        let folder: String
        let repo: String
        let revision: String
        let files: [(name: String, expectedBytes: Int64)]
    }

    static let specs: [String: Spec] = [
        "parakeet-v3": Spec(
            id: "parakeet-v3",
            folder: "parakeet-tdt-0.6b-v3-int8",
            repo: "istupakov/parakeet-tdt-0.6b-v3-onnx",
            revision: "36f28a2de19134f6ff12d6fe9da639041b92ae7f",
            files: [
                ("config.json", 131),
                ("vocab.txt", 93_939),
                ("decoder_joint-model.int8.onnx", 18_202_004),
                ("encoder-model.int8.onnx", 652_183_999)
            ]
        ),
        "canary-180m": Spec(
            id: "canary-180m",
            folder: "canary-180m-flash-mix",
            repo: "istupakov/canary-180m-flash-onnx",
            revision: "a9b578f6113a23995e1e75224ead44db1582e74b",
            files: [
                ("config.json", 193),
                ("vocab.txt", 53_555)
            ]
        ),
        "whisper-small": Spec(
            id: "whisper-small",
            folder: "whisper-small-onnx",
            repo: "onnx-community/whisper-small",
            revision: "main",
            files: [
                ("config.json", 1_900),
                ("tokenizer.json", 2_480_000)
            ]
        ),
        "whisper-turbo": Spec(
            id: "whisper-turbo",
            folder: "whisper-large-v3-turbo-onnx",
            repo: "onnx-community/whisper-large-v3-turbo",
            revision: "main",
            files: [
                ("config.json", 1_900),
                ("tokenizer.json", 2_710_000)
            ]
        )
    ]

    static var modelsRootURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SkydiveLite/SpeechModels", isDirectory: true)
    }

    static var freefallModelsRootURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Freefall/models", isDirectory: true)
    }

    /// Returns the set of model IDs whose files actually exist on disk (in SkydiveLite or Freefall).
    static func installedModelIDs() -> Set<String> {
        var result = Set<String>()
        for (id, spec) in specs {
            if isInstalled(spec) {
                result.insert(id)
            }
        }
        return result
    }

    static func isInstalled(_ spec: Spec) -> Bool {
        let candidates = [
            modelsRootURL.appendingPathComponent(spec.folder, isDirectory: true),
            freefallModelsRootURL.appendingPathComponent(spec.folder, isDirectory: true)
        ]
        let fm = FileManager.default
        return candidates.contains { dir in
            spec.files.allSatisfy { file in
                let path = dir.appendingPathComponent(file.name).path
                return fm.fileExists(atPath: path)
            }
        }
    }

    struct DownloadSource: Sendable { let label: String; let url: URL }

    static func candidateURL(repo: String, revision: String, file: String, source: String) -> URL? {
        let base = source == "hf-mirror" ? "https://hf-mirror.com" : "https://huggingface.co"
        return URL(string: "\(base)/\(repo)/resolve/\(revision)/\(file)")
    }

    /// Selects a direct Hugging Face source by a short HEAD/range probe.
    /// This does not enable a proxy and does not alter the system network settings.
    static func selectSource(repo: String, revision: String, file: String) async -> DownloadSource? {
        for source in ["huggingface", "hf-mirror"] {
            guard let url = candidateURL(repo: repo, revision: revision, file: file, source: source) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 8
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            if let (_, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse, (200...399).contains(http.statusCode) {
                return DownloadSource(label: source, url: url)
            }
        }
        return nil
    }

    /// Downloads real model files from direct Hugging Face or hf-mirror, whichever responds.
    static func download(
        id: String,
        onProgress: @escaping @Sendable (Double) -> Void,
        onSource: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws {
        guard let spec = specs[id] else {
            throw NSError(domain: "LocalSpeechModelManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unknown model \(id)"])
        }
        let targetDir = modelsRootURL.appendingPathComponent(spec.folder, isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let totalExpected = max(1, spec.files.reduce(Int64(0)) { $0 + $1.expectedBytes })
        var completedBase: Int64 = 0

        for file in spec.files {
            try Task.checkCancellation()
            let destURL = targetDir.appendingPathComponent(file.name)
            if FileManager.default.fileExists(atPath: destURL.path) {
                completedBase += file.expectedBytes
                onProgress(min(0.99, Double(completedBase) / Double(totalExpected)))
                continue
            }
            guard let source = await selectSource(repo: spec.repo, revision: spec.revision, file: file.name) else {
                throw NSError(domain: "LocalSpeechModelManager", code: 2, userInfo: [NSLocalizedDescriptionKey: "Neither Hugging Face nor hf-mirror is reachable for \(file.name)"])
            }
            onSource(source.label)
            let base = completedBase
            let fileWritten = try await FastFileDownloader.download(
                from: source.url,
                to: destURL,
                expectedSize: file.expectedBytes,
                timeoutInterval: 1800
            ) { written, _ in
                let overall = Double(base + written) / Double(totalExpected)
                onProgress(min(0.99, max(0.02, overall)))
            }
            completedBase += max(fileWritten, file.expectedBytes)
            onProgress(min(0.99, Double(completedBase) / Double(totalExpected)))
        }
        onProgress(1.0)
        logger.info("Downloaded speech model \(id, privacy: .public) to \(targetDir.path, privacy: .public)")
    }

    static func delete(id: String) throws {
        guard let spec = specs[id] else { return }
        let targetDir = modelsRootURL.appendingPathComponent(spec.folder, isDirectory: true)
        if FileManager.default.fileExists(atPath: targetDir.path) {
            try FileManager.default.removeItem(at: targetDir)
        }
        logger.info("Deleted speech model \(id, privacy: .public)")
    }
}
