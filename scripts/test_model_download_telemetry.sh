#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_source="$(mktemp /tmp/skydive-download-test.XXXXXX.swift)"
test_bin="$(mktemp /tmp/skydive-download-test.XXXXXX)"
trap 'rm -f "$test_source" "$test_bin"' EXIT
cat > "$test_source" <<'SWIFT'
import Foundation

@main
enum DownloadTelemetryTests {
    static func main() {
        var meter = ModelDownloadSpeedMeter()
        precondition(meter.update(bytes: 0, digest: "a", at: 1) == 0)
        precondition(abs(meter.update(bytes: 2_097_152, digest: "a", at: 3) - 1_048_576) < 1)
        precondition(meter.update(bytes: 512, digest: "b", at: 4) == 0)
        let currentLayer = ModelDownloadTelemetry(phase: "pulling", completedBytes: 1_048_576,
            totalBytes: 4_194_304, bytesPerSecond: 2_097_152, digest: "b")
        precondition(currentLayer.layerFraction == 0.25)
        precondition(ModelDownloadTelemetry.formatRate(3_145_728) == "3.00 MiB/s")
        precondition(OllamaCreateRequest.modelTag(from: "qwen3.5:9b") == "qwen3.5:9b")
        precondition(OllamaCreateRequest.modelTag(from: "gemma4:e4b") == "gemma4:e4b")
        let createBody = try! JSONSerialization.jsonObject(with: OllamaCreateRequest.ggufBody(
            model: "qwen3.5:9b", files: ["model-Q4_K_M.gguf": "sha256:abc", "mmproj-model.gguf": "sha256:def"])) as! [String: Any]
        precondition(createBody["model"] as? String == "qwen3.5:9b")
        precondition((createBody["files"] as? [String: String])?.count == 2)
        precondition(createBody["stream"] as? Bool == false)
        print("DOWNLOAD/OLLAMA IMPORT TESTS: PASSED=10, FAILED=0")
    }
}

enum OllamaError: Error { case pullFailed(String) }
SWIFT
swiftc Sources/SkydiveLite/Backend/Providers/ModelDownloadTelemetry.swift Sources/SkydiveLite/Backend/Providers/OllamaCreateRequest.swift "$test_source" -o "$test_bin"
"$test_bin"
