import Foundation
import Observation
import OSLog

struct ShortTermTaskMemory: Codable, Sendable, Identifiable {
    let id: UUID
    var task: String
    var steps: [String]
    var feedbackNotes: [String]
    var userNotes: [String]
    var appsTouched: [String]
    var outcome: String
    var resultSummary: String
    var timestamp: Date
    var updatedAt: Date
    var isCompacted: Bool

    enum CodingKeys: String, CodingKey {
        case id, task, steps, feedbackNotes, userNotes, appsTouched, outcome, resultSummary, timestamp, updatedAt, isCompacted
    }

    init(
        id: UUID,
        task: String,
        steps: [String],
        feedbackNotes: [String] = [],
        userNotes: [String] = [],
        appsTouched: [String] = [],
        outcome: String,
        resultSummary: String,
        timestamp: Date = Date(),
        updatedAt: Date? = nil,
        isCompacted: Bool = false
    ) {
        self.id = id
        self.task = task
        self.steps = steps
        self.feedbackNotes = feedbackNotes
        self.userNotes = userNotes
        self.appsTouched = appsTouched
        self.outcome = outcome
        self.resultSummary = resultSummary
        self.timestamp = timestamp
        self.updatedAt = updatedAt ?? timestamp
        self.isCompacted = isCompacted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        task = try c.decode(String.self, forKey: .task)
        steps = try c.decodeIfPresent([String].self, forKey: .steps) ?? []
        feedbackNotes = try c.decodeIfPresent([String].self, forKey: .feedbackNotes) ?? []
        userNotes = try c.decodeIfPresent([String].self, forKey: .userNotes) ?? []
        appsTouched = try c.decodeIfPresent([String].self, forKey: .appsTouched) ?? []
        outcome = try c.decodeIfPresent(String.self, forKey: .outcome) ?? "unknown"
        resultSummary = try c.decodeIfPresent(String.self, forKey: .resultSummary) ?? ""
        let ts = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        timestamp = ts
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? ts
        isCompacted = try c.decodeIfPresent(Bool.self, forKey: .isCompacted) ?? false
    }
}

struct LongTermMemoryEntry: Codable, Sendable, Identifiable {
    enum Category: String, Codable, Sendable {
        case preference
        case lesson
    }

    let id: String
    var category: Category
    var scope: String
    var rule: String
    var source: String
    var hitCount: Int
    var createdAt: Date
    var updatedAt: Date
    var lastAccessedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, category, scope, rule, source, hitCount, createdAt, updatedAt, lastAccessedAt
    }

    init(
        id: String,
        category: Category,
        scope: String,
        rule: String,
        source: String,
        hitCount: Int,
        createdAt: Date,
        updatedAt: Date,
        lastAccessedAt: Date? = nil
    ) {
        self.id = id
        self.category = category
        self.scope = scope
        self.rule = rule
        self.source = source
        self.hitCount = hitCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastAccessedAt = lastAccessedAt ?? updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        category = try c.decode(Category.self, forKey: .category)
        scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? "global"
        rule = try c.decode(String.self, forKey: .rule)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "reflection"
        hitCount = try c.decodeIfPresent(Int.self, forKey: .hitCount) ?? 1
        let created = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        let updated = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? created
        createdAt = created
        updatedAt = updated
        lastAccessedAt = try c.decodeIfPresent(Date.self, forKey: .lastAccessedAt) ?? updated
    }
}

struct PromptMemoryBundle: Sendable {
    let longTermLines: [String]
    let shortTermLines: [String]
}

@MainActor
@Observable final class MemoryStore {
    static let shared = MemoryStore()
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "MemoryStore")

    // Soft resource envelopes (prompt chars & on-disk bytes) — no rigid item counts or expiry cliffs.
    private static let longTermBudgetChars = 1_600
    private static let shortTermBudgetChars = 2_400
    private static let shortTermDetailByteBudget = 64 * 1024
    private static let shortTermRollupByteBudget = 128 * 1024
    private static let longTermByteBudget = 24 * 1024

    private static let timeOnlyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    // Universal credential guard to avoid writing secrets to local JSON or model prompts.
    private static let secretMarkers: [String] = [
        "sk-", "api_key", "apikey", "password", "密码", "验证码", "token=", "bearer "
    ]

    private(set) var shortTermTasks: [ShortTermTaskMemory] = []
    private(set) var longTermEntries: [LongTermMemoryEntry] = []
    private(set) var isCompacting = false

    private var nextLongTermID = 1
    private var reflectionTask: Task<Void, Never>?
    private var compactionTask: Task<Void, Never>?
    private var accessDirty = false

    var shortTermCount: Int { shortTermTasks.count }
    var longTermCount: Int { longTermEntries.count }
    var latestShortTermTask: ShortTermTaskMemory? { shortTermTasks.last }

    var storageDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SkydiveLite", isDirectory: true)
    }

    private var shortTermURL: URL {
        storageDirectoryURL.appendingPathComponent("task_memory.json")
    }

    private var longTermURL: URL {
        storageDirectoryURL.appendingPathComponent("long_term_memory.json")
    }

    private func fileSize(at url: URL) -> Int {
        Int((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0)
    }

    var storageSizeDescription: String {
        let total = fileSize(at: shortTermURL) + fileSize(at: longTermURL)
        if total == 0 { return "0 KB" }
        if total < 1024 { return "< 1 KB" }
        if total < 1_048_576 { return "\(max(1, Int((Double(total) / 1024.0).rounded()))) KB" }
        return String(format: "%.1f MB", Double(total) / 1_048_576.0)
    }

    private init() {
        loadFromDisk()
    }

    // MARK: - Persistence

    private func loadFromDisk() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let data = try? Data(contentsOf: shortTermURL),
           let decoded = try? decoder.decode([ShortTermTaskMemory].self, from: data) {
            shortTermTasks = decoded.sorted { $0.timestamp < $1.timestamp }
        }

        if let data = try? Data(contentsOf: longTermURL),
           let decoded = try? decoder.decode([LongTermMemoryEntry].self, from: data) {
            longTermEntries = decoded
            for entry in decoded {
                if entry.id.hasPrefix("m"), let num = Int(entry.id.dropFirst()) {
                    nextLongTermID = max(nextLongTermID, num + 1)
                }
            }
        }
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL) {
        do {
            try FileManager.default.createDirectory(
                at: storageDirectoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(value)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            Self.logger.warning("Failed to persist \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func saveShortTerm() {
        writeJSON(shortTermTasks, to: shortTermURL)
    }

    private func saveLongTerm() {
        accessDirty = false
        writeJSON(longTermEntries, to: longTermURL)
    }

    func flushToDisk() {
        saveShortTerm()
        if accessDirty || !FileManager.default.fileExists(atPath: longTermURL.path) {
            saveLongTerm()
        }
    }

    func clearAll() {
        reflectionTask?.cancel()
        reflectionTask = nil
        compactionTask?.cancel()
        compactionTask = nil
        isCompacting = false
        accessDirty = false
        shortTermTasks.removeAll()
        longTermEntries.removeAll()
        nextLongTermID = 1
        try? FileManager.default.removeItem(at: shortTermURL)
        try? FileManager.default.removeItem(at: longTermURL)
    }

    // MARK: - Continuous Salience Model (Smooth Hyperbolic Forgetting + Utility)

    private func shortTermSalience(_ rec: ShortTermTaskMemory, now: Date) -> Double {
        let ageHours = max(0, now.timeIntervalSince(rec.updatedAt) / 3600.0)
        let recency = 1.0 / (1.0 + ageHours / 36.0)
        let noteBonus = rec.userNotes.isEmpty ? 0.0 : 0.35
        let feedbackBonus = rec.feedbackNotes.isEmpty ? 0.0 : 0.15
        let digestPenalty = rec.outcome == "digest" ? -0.10 : 0.0
        return recency + noteBonus + feedbackBonus + digestPenalty
    }

    private func longTermSalience(_ entry: LongTermMemoryEntry, now: Date) -> Double {
        let latestTouch = max(entry.updatedAt, entry.lastAccessedAt)
        let ageHours = max(0, now.timeIntervalSince(latestTouch) / 3600.0)
        let recency = 1.0 / (1.0 + ageHours / (24.0 * 30.0))
        let reinforcement = log1p(Double(max(0, entry.hitCount))) * 0.25
        return recency + reinforcement
    }

    // MARK: - Short-Term CRUD & Updates

    func upsertShortTermTask(_ record: ShortTermTaskMemory) {
        var updated = record
        updated.updatedAt = Date()
        if let idx = shortTermTasks.firstIndex(where: { $0.id == record.id }) {
            if updated.userNotes.isEmpty && !shortTermTasks[idx].userNotes.isEmpty {
                updated.userNotes = shortTermTasks[idx].userNotes
            }
            updated.timestamp = shortTermTasks[idx].timestamp
            shortTermTasks[idx] = updated
        } else {
            shortTermTasks.append(updated)
        }
        saveShortTerm()
    }

    @discardableResult
    func annotateShortTermTask(id: UUID, note: String) -> Bool {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsSecret(trimmed) else { return false }
        guard let idx = shortTermTasks.firstIndex(where: { $0.id == id }) else { return false }
        let normalized = normalizedComparisonText(trimmed)
        let exists = shortTermTasks[idx].userNotes.contains { normalizedComparisonText($0) == normalized }
        if !exists {
            shortTermTasks[idx].userNotes.append(trimmed)
            shortTermTasks[idx].updatedAt = Date()
            saveShortTerm()
        }
        return true
    }

    func updateShortTermTask(id: UUID, task: String, resultSummary: String, userNotes: [String]) {
        guard let idx = shortTermTasks.firstIndex(where: { $0.id == id }) else { return }
        let trimmedTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTask.isEmpty {
            shortTermTasks[idx].task = trimmedTask
        }
        shortTermTasks[idx].resultSummary = resultSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        shortTermTasks[idx].userNotes = userNotes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !containsSecret($0) }
        shortTermTasks[idx].updatedAt = Date()
        saveShortTerm()
    }

    func deleteShortTermTask(id: UUID) {
        let before = shortTermTasks.count
        shortTermTasks.removeAll { $0.id == id }
        if shortTermTasks.count != before {
            saveShortTerm()
        }
    }

    // MARK: - Long-Term CRUD & Updates (Exact Dedup Locally; Semantic Merge via Model)

    @discardableResult
    func addOrUpdateLongTermEntry(
        id: String?,
        category: LongTermMemoryEntry.Category,
        scope: String,
        rule: String,
        source: String
    ) -> Bool {
        let trimmedRule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRule.isEmpty, !containsSecret(trimmedRule) else { return false }
        let normalizedScope = scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "global"
            : scope.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date()

        if let id, !id.isEmpty, let idx = longTermEntries.firstIndex(where: { $0.id == id }) {
            longTermEntries[idx].category = category
            longTermEntries[idx].scope = normalizedScope
            longTermEntries[idx].rule = trimmedRule
            longTermEntries[idx].hitCount += 1
            longTermEntries[idx].updatedAt = now
            longTermEntries[idx].lastAccessedAt = now
            saveLongTerm()
            return true
        }

        // Exact normalized-text deduplication only; semantic merging is delegated to reflection/consolidation.
        let normRule = normalizedComparisonText(trimmedRule)
        if let dupIdx = longTermEntries.firstIndex(where: {
            $0.scope.caseInsensitiveCompare(normalizedScope) == .orderedSame
                && $0.category == category
                && normalizedComparisonText($0.rule) == normRule
        }) {
            longTermEntries[dupIdx].hitCount += 1
            longTermEntries[dupIdx].updatedAt = now
            longTermEntries[dupIdx].lastAccessedAt = now
            saveLongTerm()
            return true
        }

        let newID = "m\(nextLongTermID)"
        nextLongTermID += 1
        longTermEntries.append(LongTermMemoryEntry(
            id: newID,
            category: category,
            scope: normalizedScope,
            rule: trimmedRule,
            source: source,
            hitCount: 1,
            createdAt: now,
            updatedAt: now,
            lastAccessedAt: now
        ))
        saveLongTerm()
        return true
    }

    func deleteLongTermEntry(id: String) {
        let before = longTermEntries.count
        longTermEntries.removeAll { $0.id == id }
        if longTermEntries.count != before {
            saveLongTerm()
        }
    }

    // MARK: - Unified Hybrid Retrieval & Adaptive Budget Packing

    private func rankShortTerm(query: String, frontmostBundleID: String?) -> [(rec: ShortTermTaskMemory, score: Double, hasRelevance: Bool)] {
        let now = Date()
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            return shortTermTasks
                .map { ($0, shortTermSalience($0, now: now), true) }
                .sorted { $0.1 > $1.1 }
        }

        let qTokens = extractTokenSet(from: trimmedQuery)
        let lowerQuery = trimmedQuery.lowercased()
        let frontLower = frontmostBundleID?.lowercased() ?? ""

        let docTokensList = shortTermTasks.map { rec in
            extractTokenSet(from: "\(rec.task) \(rec.resultSummary) \(rec.userNotes.joined(separator: " ")) \(rec.feedbackNotes.joined(separator: " ")) \(rec.appsTouched.joined(separator: " "))")
        }
        let idf = computeIDF(documents: docTokensList.map { $0.strong.union($0.weak) }, totalDocs: shortTermTasks.count)

        return shortTermTasks.enumerated().map { idx, rec in
            let dTokens = docTokensList[idx]
            let lex = lexicalScore(query: qTokens, doc: dTokens, idf: idf)
            let substrHit = rec.task.lowercased().contains(lowerQuery)
                || rec.resultSummary.lowercased().contains(lowerQuery)
                || rec.userNotes.contains { $0.lowercased().contains(lowerQuery) }
            let appMatch = !frontLower.isEmpty && rec.appsTouched.contains { $0.lowercased() == frontLower }
            let sal = shortTermSalience(rec, now: now)
            let relevance = lex + (substrHit ? 3.0 : 0) + (appMatch ? 1.5 : 0)
            return (rec, relevance + sal, relevance > 0)
        }
        .sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.rec.updatedAt > $1.rec.updatedAt
        }
    }

    private func rankLongTerm(query: String, frontmostBundleID: String?) -> [(entry: LongTermMemoryEntry, score: Double, hasRelevance: Bool)] {
        let now = Date()
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            return longTermEntries
                .map { ($0, longTermSalience($0, now: now), true) }
                .sorted { $0.1 > $1.1 }
        }

        let qTokens = extractTokenSet(from: trimmedQuery)
        let lowerQuery = trimmedQuery.lowercased()
        let frontLower = frontmostBundleID?.lowercased() ?? ""

        let docTokensList = longTermEntries.map { entry in
            extractTokenSet(from: "\(entry.scope) \(entry.rule)")
        }
        let idf = computeIDF(documents: docTokensList.map { $0.strong.union($0.weak) }, totalDocs: longTermEntries.count)

        return longTermEntries.enumerated().map { idx, entry in
            let dTokens = docTokensList[idx]
            let lex = lexicalScore(query: qTokens, doc: dTokens, idf: idf)
            let substrHit = entry.rule.lowercased().contains(lowerQuery)
                || entry.scope.lowercased().contains(lowerQuery)
            let scopeLower = entry.scope.lowercased()
            let isGlobal = scopeLower == "global"
            var scopeAffinity = isGlobal ? 0.8 : 0.0
            if !isGlobal {
                if !frontLower.isEmpty && (frontLower == scopeLower || frontLower.contains(scopeLower)) {
                    scopeAffinity += 3.0
                }
                let scopeShort = scopeLower.split(separator: ".").last.map(String.init) ?? scopeLower
                if scopeShort.count >= 2 && lowerQuery.contains(scopeShort) {
                    scopeAffinity += 2.5
                }
            }
            let sal = longTermSalience(entry, now: now)
            let relevance = lex + (substrHit ? 3.0 : 0) + scopeAffinity
            return (entry, relevance + sal, lex > 0 || substrHit || scopeAffinity > 0)
        }
        .sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.entry.updatedAt > $1.entry.updatedAt
        }
    }

    func searchShortTerm(
        query: String,
        frontmostBundleID: String? = nil,
        limit: Int? = nil
    ) -> [ShortTermTaskMemory] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let ranked = rankShortTerm(query: trimmed, frontmostBundleID: frontmostBundleID)
        let filtered = trimmed.isEmpty ? ranked : ranked.filter { $0.hasRelevance }
        let items = filtered.map(\.rec)
        return limit.map { Array(items.prefix($0)) } ?? items
    }

    func searchLongTerm(
        query: String,
        frontmostBundleID: String? = nil,
        limit: Int? = nil
    ) -> [LongTermMemoryEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let ranked = rankLongTerm(query: trimmed, frontmostBundleID: frontmostBundleID)
        let filtered = trimmed.isEmpty ? ranked : ranked.filter { $0.hasRelevance }
        let items = filtered.map(\.entry)
        return limit.map { Array(items.prefix($0)) } ?? items
    }

    func buildPromptMemory(for task: String, frontmostBundleID: String?) -> PromptMemoryBundle {
        let now = Date()

        // 1. Long-term memories: continuous relevance + salience packed cleanly within character budget.
        let rankedLong = rankLongTerm(query: task, frontmostBundleID: frontmostBundleID)
        let topLongScore = rankedLong.first?.score ?? 0
        var longLines: [String] = []
        var longChars = 0
        for item in rankedLong {
            // Skip clearly irrelevant entries when stronger matches exist.
            if !longLines.isEmpty && !item.hasRelevance && item.score < topLongScore * 0.25 {
                continue
            }
            let tag = item.entry.category == .preference ? "Preference" : "Lesson"
            var line = "[\(tag)][\(item.entry.scope)] \(item.entry.rule)"
            if longLines.isEmpty && line.count > Self.longTermBudgetChars {
                line = String(line.prefix(Self.longTermBudgetChars))
            } else if !longLines.isEmpty && longChars + line.count + 4 > Self.longTermBudgetChars {
                break
            }
            longLines.append(line)
            longChars += line.count + 4
            if let idx = longTermEntries.firstIndex(where: { $0.id == item.entry.id }) {
                longTermEntries[idx].lastAccessedAt = now
                accessDirty = true
            }
        }

        // 2. Short-term memories: latest task for immediate conversational continuity + salience/relevance packing.
        let calendar = Calendar.current
        func formatShortLine(_ rec: ShortTermTaskMemory, detailed: Bool) -> String {
            let timeLabel = calendar.isDateInToday(rec.timestamp)
                ? Self.timeOnlyFormatter.string(from: rec.timestamp)
                : Self.dateTimeFormatter.string(from: rec.timestamp)
            let notesSuffix = rec.userNotes.isEmpty
                ? ""
                : " | Notes: \(rec.userNotes.joined(separator: "; "))"
            if detailed && !rec.isCompacted && !rec.steps.isEmpty {
                let stepsSummary = rec.steps.joined(separator: " -> ")
                return "[\(timeLabel)] Task: \"\(rec.task)\" | Outcome: \(rec.outcome) | Steps: \(stepsSummary) | Result: \(rec.resultSummary)\(notesSuffix)"
            }
            return "[\(timeLabel)] Task: \"\(rec.task)\" | Outcome: \(rec.outcome) | Result: \(rec.resultSummary)\(notesSuffix)"
        }

        let rankedShort = rankShortTerm(query: task, frontmostBundleID: frontmostBundleID)
        var chosenIDs = Set<UUID>()
        var chosenShort: [(rec: ShortTermTaskMemory, line: String)] = []
        var shortChars = 0

        func tryPack(_ rec: ShortTermTaskMemory, preferDetailed: Bool) {
            guard !chosenIDs.contains(rec.id) else { return }
            var line = formatShortLine(rec, detailed: preferDetailed)
            let remaining = Self.shortTermBudgetChars - shortChars
            if chosenShort.isEmpty && line.count > Self.shortTermBudgetChars {
                line = String(line.prefix(Self.shortTermBudgetChars))
            } else if line.count + 4 > remaining {
                // Gracefully degrade to compact format before skipping.
                line = formatShortLine(rec, detailed: false)
                if line.count + 4 > remaining {
                    return
                }
            }
            chosenIDs.insert(rec.id)
            chosenShort.append((rec, line))
            shortChars += line.count + 4
        }

        if let latest = shortTermTasks.last {
            tryPack(latest, preferDetailed: true)
        }
        let topShortScore = rankedShort.first?.score ?? 0
        for (idx, item) in rankedShort.enumerated() {
            if shortChars >= Self.shortTermBudgetChars { break }
            if !chosenShort.isEmpty && !item.hasRelevance && item.score < topShortScore * 0.2 {
                continue
            }
            tryPack(item.rec, preferDetailed: idx == 0)
        }
        let shortLines = chosenShort.sorted { $0.rec.timestamp < $1.rec.timestamp }.map(\.line)

        return PromptMemoryBundle(longTermLines: longLines, shortTermLines: shortLines)
    }

    // MARK: - Single Unified Reflection Pass

    func reflectOnCompletedTask(
        _ record: ShortTermTaskMemory,
        previousTask: ShortTermTaskMemory?,
        config: ProviderConfig
    ) {
        guard !record.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard canRunLLM(config: config) else { return }

        let prevSection: String
        if let prev = previousTask, prev.id != record.id {
            let elapsedLabel = relativeElapsed(from: prev.updatedAt, to: record.timestamp)
            prevSection = """
            Preceding task (\(elapsedLabel)):
            - Task: "\(prev.task)"
            - Outcome: \(prev.outcome)
            - Steps: \(prev.steps.joined(separator: " -> "))
            - Result: \(prev.resultSummary)
            - Existing notes: \(prev.userNotes.joined(separator: " | "))
            - Apps: \(prev.appsTouched.joined(separator: ", "))
            """
        } else {
            prevSection = "(none)"
        }

        let context = """
        \(prevSection)

        Latest task:
        - Task: "\(record.task)"
        - Outcome: \(record.outcome)
        - Steps: \(record.steps.joined(separator: " -> "))
        - Result: \(record.resultSummary)
        - Execution feedback/errors: \(record.feedbackNotes.joined(separator: " | "))
        - Apps: \(record.appsTouched.joined(separator: ", "))
        """

        // Gather relevant existing long-term memories within a clean budget.
        let rankedLong = rankLongTerm(query: context, frontmostBundleID: record.appsTouched.last)
        var existingLines: [String] = []
        var existingChars = 0
        for item in rankedLong {
            let line = "- [\(item.entry.id)] (\(item.entry.category.rawValue), scope=\(item.entry.scope)) \(item.entry.rule)"
            if existingChars + line.count > 2_000 { break }
            existingLines.append(line)
            existingChars += line.count + 1
        }

        let systemPrompt = """
        You maintain general short-term and long-term memory for a desktop assistant.
        Use your judgment to decide whether the latest event warrants updating memory:
        - "short_term_notes": optional concise notes to attach to the "previous" or "current" task (for example, if the latest message clarifies, corrects, or adds context to the preceding task).
        - "upsert": durable long-term memories worth keeping across future tasks:
          - "preference": user habits, tool/workflow preferences, or explicit standing requests.
          - "lesson": reusable operational lessons distilled from errors, failures, constraints, or user corrections.
          Reuse an existing id when refining or merging with an existing memory.
        - "remove_ids": existing memory ids contradicted or superseded by the new information.
        Never store passwords, API keys, tokens, or transient one-off chatter.
        If nothing needs changing, return {"short_term_notes":[],"upsert":[],"remove_ids":[]}.
        Return ONLY valid JSON:
        {"short_term_notes":[{"target":"previous|current","note":"..."}],"upsert":[{"id":null,"category":"preference|lesson","scope":"global or bundleID","rule":"..."}],"remove_ids":[]}
        """

        let userPrompt = """
        Relevant existing long-term memories:
        \(existingLines.isEmpty ? "(none)" : existingLines.joined(separator: "\n"))

        Event:
        \(context)
        """

        let prevID = previousTask?.id
        let currID = record.id

        reflectionTask?.cancel()
        reflectionTask = Task { @MainActor [weak self] in
            do {
                let raw = try await OpenAICompatibleProvider.completeTextJSON(
                    config: config,
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt
                )
                guard !Task.isCancelled, let self else { return }
                self.applyReflectionJSON(raw, previousID: prevID, currentID: currID)
                self.scheduleAutoCompactionIfNeeded(config: config)
            } catch is CancellationError {
                // Coalesced by newer reflection.
            } catch {
                Self.logger.debug("Memory reflection skipped: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func applyReflectionJSON(_ raw: String, previousID: UUID?, currentID: UUID) {
        struct NoteItem: Decodable {
            let target: String
            let note: String
        }
        struct UpsertItem: Decodable {
            let id: String?
            let category: String
            let scope: String?
            let rule: String
        }
        struct ReflectionPayload: Decodable {
            let short_term_notes: [NoteItem]?
            let upsert: [UpsertItem]?
            let remove_ids: [String]?
        }

        guard let jsonString = extractJSONObject(from: raw),
              let data = jsonString.data(using: .utf8),
              let payload = try? JSONDecoder().decode(ReflectionPayload.self, from: data) else {
            return
        }

        for item in payload.short_term_notes ?? [] {
            let targetID = item.target.lowercased().contains("prev") ? previousID : currentID
            if let targetID {
                _ = annotateShortTermTask(id: targetID, note: item.note)
            }
        }

        if let removeIDs = payload.remove_ids, !removeIDs.isEmpty {
            let removeSet = Set(removeIDs)
            let before = longTermEntries.count
            longTermEntries.removeAll { removeSet.contains($0.id) }
            if longTermEntries.count != before {
                saveLongTerm()
            }
        }

        for item in payload.upsert ?? [] {
            let category: LongTermMemoryEntry.Category = item.category.lowercased().contains("pref") ? .preference : .lesson
            let scope = item.scope?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "global"
            _ = addOrUpdateLongTermEntry(
                id: item.id,
                category: category,
                scope: scope.isEmpty ? "global" : scope,
                rule: item.rule,
                source: "reflection"
            )
        }
    }

    // MARK: - Storage-Pressure-Driven Adaptive Compaction

    func compactNow(config: ProviderConfig?) {
        if shedLowestSalienceShortTermDetails(force: true) {
            saveShortTerm()
        }
        scheduleAutoCompactionIfNeeded(config: config, force: true)
    }

    func scheduleAutoCompactionIfNeeded(config: ProviderConfig?, force: Bool = false) {
        if shedLowestSalienceShortTermDetails(force: force) {
            saveShortTerm()
        }

        guard force || !isCompacting else { return }
        if force {
            compactionTask?.cancel()
            compactionTask = nil
        }

        let shortBytes = fileSize(at: shortTermURL)
        let longBytes = fileSize(at: longTermURL)
        let compactedCandidates = shortTermTasks.filter { $0.isCompacted && $0.outcome != "digest" }

        let shouldRollupShort = shortBytes > Self.shortTermRollupByteBudget
            || (force && compactedCandidates.count >= 2)
        let shouldConsolidateLong = longBytes > Self.longTermByteBudget
            || (force && longTermEntries.count >= 2)

        guard shouldRollupShort || shouldConsolidateLong else { return }

        guard let config, canRunLLM(config: config) else {
            if shortBytes > Self.shortTermRollupByteBudget * 2 {
                rollupLowestSalienceShortTermLocally()
            }
            return
        }

        isCompacting = true
        compactionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isCompacting = false }

            if shouldRollupShort {
                await self.rollupLowestSalienceShortTermWithLLM(config: config, force: force)
            }
            guard !Task.isCancelled else { return }
            if shouldConsolidateLong {
                await self.consolidateLongTermWithLLM(config: config)
            }
        }
    }

    private func shedLowestSalienceShortTermDetails(force: Bool) -> Bool {
        let currentBytes = fileSize(at: shortTermURL)
        guard force || currentBytes > Self.shortTermDetailByteBudget else { return false }
        let now = Date()
        let latestID = shortTermTasks.last?.id

        // Always keep the single latest task untouched for immediate continuity; shed lowest-salience first.
        let orderedIndices = shortTermTasks.indices
            .filter { shortTermTasks[$0].id != latestID && !shortTermTasks[$0].isCompacted }
            .sorted { shortTermSalience(shortTermTasks[$0], now: now) < shortTermSalience(shortTermTasks[$1], now: now) }

        var estimatedBytes = currentBytes
        var changed = false
        for i in orderedIndices {
            if !force && estimatedBytes <= Self.shortTermDetailByteBudget { break }
            let droppedStepsBytes = shortTermTasks[i].steps.reduce(0) { $0 + $1.utf8.count + 4 }
            let droppedFeedbackBytes = shortTermTasks[i].feedbackNotes.reduce(0) { $0 + $1.utf8.count + 4 }
            if shortTermTasks[i].resultSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !shortTermTasks[i].steps.isEmpty {
                let last = shortTermTasks[i].steps.last ?? ""
                shortTermTasks[i].resultSummary = "\(shortTermTasks[i].steps.count) steps; last: \(last)"
            }
            shortTermTasks[i].steps.removeAll()
            shortTermTasks[i].feedbackNotes.removeAll()
            shortTermTasks[i].isCompacted = true
            estimatedBytes = max(0, estimatedBytes - droppedStepsBytes - droppedFeedbackBytes)
            changed = true
        }
        return changed
    }

    private func rollupLowestSalienceShortTermLocally() {
        let now = Date()
        let candidates = shortTermTasks
            .filter { $0.isCompacted && $0.outcome != "digest" }
            .sorted { shortTermSalience($0, now: now) < shortTermSalience($1, now: now) }
        guard candidates.count >= 2 else { return }
        let batch = Array(candidates.prefix(max(2, candidates.count / 2)))
        var grouped: [String: [ShortTermTaskMemory]] = [:]
        for rec in batch {
            grouped[rec.appsTouched.first ?? "general", default: []].append(rec)
        }
        let batchIDs = Set(batch.map(\.id))
        var digests: [ShortTermTaskMemory] = []
        for (appKey, items) in grouped {
            let apps = Array(Set(items.flatMap(\.appsTouched))).sorted()
            let notes = Array(Set(items.flatMap(\.userNotes)))
            let earliest = items.map(\.timestamp).min() ?? now
            let latest = items.map(\.updatedAt).max() ?? earliest
            let preview = items.map(\.task).joined(separator: "; ")
            digests.append(ShortTermTaskMemory(
                id: UUID(),
                task: "Digest (\(items.count), \(appKey))",
                steps: [],
                feedbackNotes: [],
                userNotes: notes,
                appsTouched: apps,
                outcome: "digest",
                resultSummary: preview,
                timestamp: earliest,
                updatedAt: latest,
                isCompacted: true
            ))
        }
        shortTermTasks.removeAll { batchIDs.contains($0.id) }
        shortTermTasks.append(contentsOf: digests)
        shortTermTasks.sort { $0.timestamp < $1.timestamp }
        saveShortTerm()
    }

    private func rollupLowestSalienceShortTermWithLLM(config: ProviderConfig, force: Bool) async {
        let now = Date()
        let candidates = shortTermTasks
            .filter { $0.isCompacted && $0.outcome != "digest" }
            .sorted { shortTermSalience($0, now: now) < shortTermSalience($1, now: now) }
        guard candidates.count >= 2 else { return }

        // Gather lowest-salience items up to a clean LLM input budget.
        var batch: [ShortTermTaskMemory] = []
        var textLines: [String] = []
        var chars = 0
        for rec in candidates {
            let notes = rec.userNotes.isEmpty ? "" : " | Notes: \(rec.userNotes.joined(separator: "; "))"
            let line = "[\(Self.dateTimeFormatter.string(from: rec.timestamp))] \(rec.task) | \(rec.outcome) | \(rec.resultSummary)\(notes)"
            if !batch.isEmpty && chars + line.count > 4_000 { break }
            batch.append(rec)
            textLines.append(line)
            chars += line.count + 1
            if !force && batch.count >= max(2, candidates.count / 2) { break }
        }
        guard batch.count >= 2 else { return }

        let systemPrompt = """
        Summarize these lower-salience past task records into concise episodic digest entries that preserve outcomes, user corrections, and recurring patterns. Never include secrets.
        Also optionally emit any durable long-term preferences or lessons worth keeping.
        Return ONLY valid JSON:
        {"digests":[{"topic":"...","summary":"...","apps":["bundleID"],"notes":["..."]}],"upsert":[{"category":"preference|lesson","scope":"global or bundleID","rule":"..."}]}
        """
        let userPrompt = "Past tasks to summarize:\n\(textLines.joined(separator: "\n"))"

        do {
            let raw = try await OpenAICompatibleProvider.completeTextJSON(
                config: config,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt
            )
            guard !Task.isCancelled else { return }
            struct DigestItem: Decodable {
                let topic: String
                let summary: String
                let apps: [String]?
                let notes: [String]?
            }
            struct UpsertItem: Decodable {
                let category: String
                let scope: String?
                let rule: String
            }
            struct RollupPayload: Decodable {
                let digests: [DigestItem]?
                let upsert: [UpsertItem]?
            }
            guard let jsonString = extractJSONObject(from: raw),
                  let data = jsonString.data(using: .utf8),
                  let payload = try? JSONDecoder().decode(RollupPayload.self, from: data),
                  let digestItems = payload.digests, !digestItems.isEmpty else {
                return
            }

            let earliest = batch.map(\.timestamp).min() ?? now
            let latest = batch.map(\.updatedAt).max() ?? earliest
            let batchIDs = Set(batch.map(\.id))
            let newRecords = digestItems.compactMap { item -> ShortTermTaskMemory? in
                let topic = item.topic.trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !topic.isEmpty, !summary.isEmpty, !containsSecret(summary) else { return nil }
                return ShortTermTaskMemory(
                    id: UUID(),
                    task: "Digest: \(topic)",
                    steps: [],
                    feedbackNotes: [],
                    userNotes: (item.notes ?? []).filter { !$0.isEmpty && !containsSecret($0) },
                    appsTouched: item.apps ?? [],
                    outcome: "digest",
                    resultSummary: summary,
                    timestamp: earliest,
                    updatedAt: latest,
                    isCompacted: true
                )
            }
            guard !newRecords.isEmpty else { return }
            shortTermTasks.removeAll { batchIDs.contains($0.id) }
            shortTermTasks.append(contentsOf: newRecords)
            shortTermTasks.sort { $0.timestamp < $1.timestamp }
            saveShortTerm()

            for item in payload.upsert ?? [] {
                let cat: LongTermMemoryEntry.Category = item.category.lowercased().contains("pref") ? .preference : .lesson
                let scope = item.scope?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "global"
                _ = addOrUpdateLongTermEntry(id: nil, category: cat, scope: scope.isEmpty ? "global" : scope, rule: item.rule, source: "compaction")
            }
        } catch {
            Self.logger.debug("Short-term rollup skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func consolidateLongTermWithLLM(config: ProviderConfig) async {
        guard longTermEntries.count >= 2 else { return }
        let now = Date()
        let ordered = longTermEntries.sorted { longTermSalience($0, now: now) < longTermSalience($1, now: now) }

        var batch: [LongTermMemoryEntry] = []
        var lines: [String] = []
        var chars = 0
        for entry in ordered {
            let line = "- [\(entry.id)] (\(entry.category.rawValue), scope=\(entry.scope), hits=\(entry.hitCount)) \(entry.rule)"
            if !batch.isEmpty && chars + line.count > 4_000 { break }
            batch.append(entry)
            lines.append(line)
            chars += line.count + 1
        }
        guard batch.count >= 2 else { return }

        let batchIDs = Set(batch.map(\.id))
        let systemPrompt = """
        Review these long-term memories and naturally consolidate only genuinely overlapping or redundant rules into clearer, general, reusable entries.
        Keep distinct useful preferences and lessons separate. Never invent or store secrets.
        Return ONLY valid JSON:
        {"merged":[{"replace_ids":["m1","m2"],"category":"preference|lesson","scope":"global or bundleID","rule":"..."}]}
        If nothing needs merging, return {"merged":[]}.
        """
        let userPrompt = "Long-term memories:\n\(lines.joined(separator: "\n"))"

        do {
            let raw = try await OpenAICompatibleProvider.completeTextJSON(
                config: config,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt
            )
            guard !Task.isCancelled else { return }
            struct MergeItem: Decodable {
                let replace_ids: [String]
                let category: String
                let scope: String?
                let rule: String
            }
            struct MergePayload: Decodable {
                let merged: [MergeItem]?
            }
            guard let jsonString = extractJSONObject(from: raw),
                  let data = jsonString.data(using: .utf8),
                  let payload = try? JSONDecoder().decode(MergePayload.self, from: data),
                  let merges = payload.merged, !merges.isEmpty else {
                return
            }

            var changed = false
            for m in merges {
                let ids = Set(m.replace_ids)
                let cleanRule = m.rule.trimmingCharacters(in: .whitespacesAndNewlines)
                guard ids.count >= 2,
                      ids.allSatisfy({ batchIDs.contains($0) }),
                      !cleanRule.isEmpty,
                      !containsSecret(cleanRule) else {
                    continue
                }
                let existing = longTermEntries.filter { ids.contains($0.id) }
                guard existing.count >= 2 else { continue }
                let totalHits = existing.reduce(0) { $0 + $1.hitCount }
                let earliest = existing.map(\.createdAt).min() ?? now
                longTermEntries.removeAll { ids.contains($0.id) }
                let category: LongTermMemoryEntry.Category = m.category.lowercased().contains("pref") ? .preference : .lesson
                let scope = m.scope?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "global"
                let newID = "m\(nextLongTermID)"
                nextLongTermID += 1
                longTermEntries.append(LongTermMemoryEntry(
                    id: newID,
                    category: category,
                    scope: scope.isEmpty ? "global" : scope,
                    rule: cleanRule,
                    source: "consolidation",
                    hitCount: totalHits,
                    createdAt: earliest,
                    updatedAt: now,
                    lastAccessedAt: now
                ))
                changed = true
            }
            if changed { saveLongTerm() }
        } catch {
            Self.logger.debug("Long-term consolidation skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Helpers

    private func canRunLLM(config: ProviderConfig) -> Bool {
        let preset = ModelProviderPreset.find(config.providerID)
        if preset.requiresKey && config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        return !config.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func relativeElapsed(from earlier: Date, to later: Date) -> String {
        let seconds = max(0, later.timeIntervalSince(earlier))
        if seconds < 60 { return "\(Int(seconds))s ago" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86_400))d ago"
    }

    private func normalizedComparisonText(_ text: String) -> String {
        String(text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation })
    }

    private func extractJSONObject(from raw: String) -> String? {
        let cleaned = raw
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```JSON", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}") else {
            return nil
        }
        return String(cleaned[start...end])
    }

    private struct TokenSet {
        let strong: Set<String>
        let weak: Set<String>
    }

    private func extractTokenSet(from text: String) -> TokenSet {
        let lower = text.lowercased()
        var strong = Set<String>()
        var weak = Set<String>()
        var wordBuf = ""
        var cjkChars: [Character] = []

        func flushWord() {
            if wordBuf.count >= 2 { strong.insert(wordBuf) }
            wordBuf.removeAll(keepingCapacity: true)
        }
        func flushCJK() {
            for ch in cjkChars { weak.insert(String(ch)) }
            if cjkChars.count >= 2 {
                for i in 0..<(cjkChars.count - 1) {
                    strong.insert(String([cjkChars[i], cjkChars[i + 1]]))
                }
            }
            cjkChars.removeAll(keepingCapacity: true)
        }

        for ch in lower {
            if ch.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
                flushWord()
                cjkChars.append(ch)
            } else if ch.isLetter || ch.isNumber {
                flushCJK()
                wordBuf.append(ch)
            } else {
                flushWord()
                flushCJK()
            }
        }
        flushWord()
        flushCJK()
        return TokenSet(strong: strong, weak: weak)
    }

    private func computeIDF(documents: [Set<String>], totalDocs: Int) -> [String: Double] {
        guard totalDocs > 0 else { return [:] }
        var freq: [String: Int] = [:]
        for doc in documents {
            for token in doc {
                freq[token, default: 0] += 1
            }
        }
        let n = Double(totalDocs)
        var idf: [String: Double] = [:]
        for (token, df) in freq {
            idf[token] = log((n + 1.0) / (Double(df) + 1.0)) + 1.0
        }
        return idf
    }

    private func lexicalScore(query: TokenSet, doc: TokenSet, idf: [String: Double]) -> Double {
        var score = 0.0
        for token in query.strong where doc.strong.contains(token) {
            score += idf[token] ?? 1.0
        }
        for token in query.weak where doc.weak.contains(token) {
            score += (idf[token] ?? 1.0) * 0.25
        }
        return score
    }

    private func containsSecret(_ text: String) -> Bool {
        let lower = text.lowercased()
        return Self.secretMarkers.contains(where: { lower.contains($0) })
    }
}
