import Foundation

/// High-throughput, byte-level resumable file downloader backed by `URLSessionDataDelegate`.
/// Streams native CFNetwork `Data` chunks directly to a persistent `.part` file at full line speed.
/// If a download fails or is cancelled mid-way, the `.part` file is preserved on disk and the next
/// call resumes from the exact byte offset via HTTP `Range: bytes=<offset>-`.
enum FastFileDownloader {
    static func partURL(for destinationURL: URL) -> URL {
        destinationURL.appendingPathExtension("part")
    }

    static func existingPartialSize(for destinationURL: URL) -> Int64 {
        let part = partURL(for: destinationURL)
        return (try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? Int64) ?? 0
    }

    static func download(
        from url: URL,
        to destinationURL: URL,
        expectedSize: Int64? = nil,
        timeoutInterval: TimeInterval = 3600,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> Int64 {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let part = partURL(for: destinationURL)
        var consecutiveStalls = 0
        let maxConsecutiveStalls = 6

        while true {
            try Task.checkCancellation()
            var existingOffset = existingPartialSize(for: destinationURL)

            // If the .part file already reached the exact expected size, commit it immediately.
            if let expectedSize, expectedSize > 0, existingOffset == expectedSize {
                try? fm.removeItem(at: destinationURL)
                try fm.moveItem(at: part, to: destinationURL)
                onProgress(expectedSize, expectedSize)
                return expectedSize
            }
            // If .part somehow exceeded expectedSize (corrupt), reset it.
            if let expectedSize, expectedSize > 0, existingOffset > expectedSize {
                try? fm.removeItem(at: part)
                existingOffset = 0
            }

            if existingOffset > 0 {
                onProgress(existingOffset, expectedSize ?? existingOffset)
            }

            do {
                return try await runRequest(
                    url: url,
                    destinationURL: destinationURL,
                    partURL: part,
                    resumeOffset: existingOffset,
                    expectedSize: expectedSize,
                    timeoutInterval: timeoutInterval,
                    onProgress: onProgress
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let err as NSError where err.domain == "FastFileDownloader" && err.code == 416 {
                // Range Not Satisfiable: clear stale .part and retry cleanly from byte 0.
                try? fm.removeItem(at: part)
                consecutiveStalls += 1
                if consecutiveStalls > maxConsecutiveStalls { throw err }
                continue
            } catch let err as URLError where
                [.networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet, .dnsLookupFailed, .dataNotAllowed].contains(err.code) {
                let newOffset = existingPartialSize(for: destinationURL)
                if newOffset > existingOffset {
                    // Forward progress was made before the drop; reset stall counter and resume immediately.
                    consecutiveStalls = 0
                } else {
                    consecutiveStalls += 1
                }
                guard consecutiveStalls <= maxConsecutiveStalls else {
                    throw err
                }
                let delayMs = min(5000, 1000 * max(1, consecutiveStalls))
                try await Task.sleep(for: .milliseconds(delayMs))
                continue
            }
        }
    }

    private static func runRequest(
        url: URL,
        destinationURL: URL,
        partURL: URL,
        resumeOffset: Int64,
        expectedSize: Int64?,
        timeoutInterval: TimeInterval,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> Int64 {
        let delegate = ResumableDelegate(
            destinationURL: destinationURL,
            partURL: partURL,
            resumeOffset: resumeOffset,
            expectedSize: expectedSize,
            onProgress: onProgress
        )
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = timeoutInterval
        config.httpMaximumConnectionsPerHost = 6
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutInterval
        if resumeOffset > 0 {
            request.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldStart = delegate.attachAndShouldResume(
                    continuation: continuation,
                    task: session.dataTask(with: request)
                )
                if shouldStart {
                    delegate.resumeTask()
                }
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private final class ResumableDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let destinationURL: URL
        let partURL: URL
        let expectedSize: Int64?
        let onProgress: @Sendable (Int64, Int64) -> Void

        private let lock = NSLock()
        private var continuation: CheckedContinuation<Int64, Error>?
        private weak var task: URLSessionDataTask?
        private var cancelledBeforeStart = false

        private var fileHandle: FileHandle?
        private var currentOffset: Int64
        private var totalExpectedBytes: Int64
        private var lastReportedTime: TimeInterval = 0
        private var finishError: Error?

        init(
            destinationURL: URL,
            partURL: URL,
            resumeOffset: Int64,
            expectedSize: Int64?,
            onProgress: @escaping @Sendable (Int64, Int64) -> Void
        ) {
            self.destinationURL = destinationURL
            self.partURL = partURL
            self.currentOffset = resumeOffset
            self.expectedSize = expectedSize
            self.totalExpectedBytes = expectedSize ?? 0
            self.onProgress = onProgress
        }

        func attachAndShouldResume(continuation: CheckedContinuation<Int64, Error>, task: URLSessionDataTask) -> Bool {
            let shouldCancelNow: Bool = lock.withLock {
                if cancelledBeforeStart || Task.isCancelled {
                    cancelledBeforeStart = true
                    self.task = nil
                    return true
                }
                self.continuation = continuation
                self.task = task
                return false
            }
            if shouldCancelNow {
                task.cancel()
                continuation.resume(throwing: CancellationError())
                return false
            }
            return true
        }

        func resumeTask() {
            lock.withLock { task }?.resume()
        }

        func cancel() {
            let t: URLSessionDataTask? = lock.withLock {
                cancelledBeforeStart = true
                return task
            }
            t?.cancel()
        }

        private func closeHandle() {
            if let handle = fileHandle {
                try? handle.synchronize()
                try? handle.close()
                fileHandle = nil
            }
        }

        private func resumeOnce(with result: Result<Int64, Error>) {
            let cont: CheckedContinuation<Int64, Error>? = lock.withLock {
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                finishError = NSError(domain: "FastFileDownloader", code: -1, userInfo: [NSLocalizedDescriptionKey: "Non-HTTP response"])
                completionHandler(.cancel)
                return
            }

            guard (200...299).contains(http.statusCode) else {
                finishError = NSError(
                    domain: "FastFileDownloader",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                )
                completionHandler(.cancel)
                return
            }

            let fm = FileManager.default
            do {
                if http.statusCode == 206 && currentOffset > 0 {
                    // Server honored Range header: validate Content-Range and existing .part file.
                    guard fm.fileExists(atPath: partURL.path) else {
                        finishError = NSError(
                            domain: "FastFileDownloader",
                            code: -2,
                            userInfo: [NSLocalizedDescriptionKey: "Partial file missing on 206 resume"]
                        )
                        completionHandler(.cancel)
                        return
                    }
                    if let contentRange = http.value(forHTTPHeaderField: "Content-Range") {
                        // Expected format: "bytes <start>-<end>/<total>"
                        let expectedPrefix = "bytes \(currentOffset)-"
                        guard contentRange.lowercased().hasPrefix(expectedPrefix) else {
                            finishError = NSError(
                                domain: "FastFileDownloader",
                                code: 416,
                                userInfo: [NSLocalizedDescriptionKey: "Unexpected Content-Range: \(contentRange)"]
                            )
                            completionHandler(.cancel)
                            return
                        }
                        if let slash = contentRange.lastIndex(of: "/"),
                           let total = Int64(contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces)),
                           total > 0 {
                            totalExpectedBytes = total
                        }
                    }
                    let handle = try FileHandle(forWritingTo: partURL)
                    try handle.seekToEnd()
                    fileHandle = handle
                    if totalExpectedBytes <= 0 {
                        let remaining = http.expectedContentLength > 0 ? http.expectedContentLength : 0
                        totalExpectedBytes = remaining > 0 ? currentOffset + remaining : (expectedSize ?? 0)
                    }
                } else {
                    // Full download (200 OK): overwrite .part from byte 0. Prefer real Content-Length.
                    currentOffset = 0
                    fm.createFile(atPath: partURL.path, contents: nil)
                    fileHandle = try FileHandle(forWritingTo: partURL)
                    if http.expectedContentLength > 0 {
                        totalExpectedBytes = http.expectedContentLength
                    } else {
                        totalExpectedBytes = expectedSize ?? 0
                    }
                }
                completionHandler(.allow)
            } catch {
                finishError = error
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard finishError == nil, let handle = fileHandle else { return }
            do {
                try handle.write(contentsOf: data)
                currentOffset += Int64(data.count)
                let now = ProcessInfo.processInfo.systemUptime
                let shouldReport: Bool = lock.withLock {
                    if now - lastReportedTime >= 0.1 || (totalExpectedBytes > 0 && currentOffset >= totalExpectedBytes) {
                        lastReportedTime = now
                        return true
                    }
                    return false
                }
                if shouldReport {
                    onProgress(currentOffset, max(totalExpectedBytes, currentOffset))
                }
            } catch {
                finishError = error
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            closeHandle()

            if let finishError {
                // Keep .part on disk for resume on next attempt.
                resumeOnce(with: .failure(finishError))
                return
            }
            if let error {
                // Keep .part on disk for resume on next attempt.
                if (error as NSError).code == NSURLErrorCancelled {
                    resumeOnce(with: .failure(CancellationError()))
                } else {
                    resumeOnce(with: .failure(error))
                }
                return
            }

            // Verify expected byte length before committing .part -> destinationURL.
            if totalExpectedBytes > 0 && currentOffset != totalExpectedBytes {
                resumeOnce(with: .failure(NSError(
                    domain: "FastFileDownloader",
                    code: -3,
                    userInfo: [NSLocalizedDescriptionKey: "Incomplete download (\(currentOffset)/\(totalExpectedBytes) bytes)"]
                )))
                return
            }

            // Completed cleanly: commit .part -> destinationURL atomically.
            let fm = FileManager.default
            do {
                try? fm.removeItem(at: destinationURL)
                try fm.moveItem(at: partURL, to: destinationURL)
                onProgress(currentOffset, max(totalExpectedBytes, currentOffset))
                resumeOnce(with: .success(currentOffset))
            } catch {
                resumeOnce(with: .failure(error))
            }
        }
    }
}
