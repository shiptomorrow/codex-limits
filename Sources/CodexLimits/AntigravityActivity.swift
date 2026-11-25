import Foundation

enum AntigravityActivityReader {
    static func loadIntervals(
        since: Date,
        now: Date
    ) async throws -> [ActivityInterval] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = defaultBrainRoots(home: home)
        let cache = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first?
            .appendingPathComponent("com.github.thrr87.CodexLimits", isDirectory: true)
            .appendingPathComponent("ActivityCache", isDirectory: true)
            .appendingPathComponent("antigravity-events-v1.json")
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("codex-limits-antigravity-events-v1.json")
        return try await loadIntervals(
            since: since,
            now: now,
            brainRoots: roots,
            cacheURL: cache
        )
    }

    static func loadIntervals(
        since: Date,
        now: Date,
        brainRoots: [URL],
        cacheURL: URL
    ) async throws -> [ActivityInterval] {
        try await Task.detached(priority: .utility) {
            try AntigravityActivityCache(brainRoots: brainRoots, cacheURL: cacheURL)
                .loadIntervals(since: since, now: now)
        }.value
    }

    nonisolated static func defaultBrainRoots(home: URL) -> [URL] {
        var roots: [URL] = []
        let t3Providers = home
            .appendingPathComponent(".t3", isDirectory: true)
            .appendingPathComponent("userdata", isDirectory: true)
            .appendingPathComponent("providers", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: t3Providers,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let brain = entry
                    .appendingPathComponent("antigravity-acp", isDirectory: true)
                    .appendingPathComponent("brain", isDirectory: true)
                if FileManager.default.fileExists(atPath: brain.path) {
                    roots.append(brain)
                }
            }
        }
        let standaloneBrain = home
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)
        if FileManager.default.fileExists(atPath: standaloneBrain.path) {
            roots.append(standaloneBrain)
        }
        return roots
    }
}

/// Reconstructs active Antigravity runtime from local `transcript.jsonl` files.
///
/// A turn runs from a user input event through subsequent model actions until
/// the next user prompt or an idle gap longer than `WeeklyPaceCalculator.idleGap`.
struct AntigravityActivityCache {
    private struct Store: Codable {
        let version: Int
        var files: [String: Entry]
    }

    private struct Entry: Codable {
        var observedSize: Int64
        var modificationTime: TimeInterval?
        var parsedOffset: Int64
        var prefixGuard: Data
        var events: [Event]
    }

    struct Event: Codable, Equatable {
        let date: Date
        let isPrompt: Bool
    }

    private static let formatVersion = 1
    private static let guardLength = 1_024
    private static let maximumSessionFileSize: Int64 = 200_000_000
    private static let retention: TimeInterval = 45 * 86_400

    let brainRoots: [URL]
    let cacheURL: URL

    func loadIntervals(since: Date, now: Date) throws -> [ActivityInterval] {
        var store = loadStore()
        var changed = false

        let files = transcriptFiles(modifiedSince: since)
        for file in files {
            var cached = store.files[file.key]
            if let entry = cached {
                if file.size == entry.observedSize && file.modificationTime == entry.modificationTime {
                    continue
                }
                let canAppend = file.size >= entry.parsedOffset
                    && (try? read(file: file.url, count: Int64(entry.prefixGuard.count))) == entry.prefixGuard
                if !canAppend {
                    cached = nil
                }
            }

            var entry = cached ?? Entry(
                observedSize: 0,
                modificationTime: nil,
                parsedOffset: 0,
                prefixGuard: Data(),
                events: []
            )
            let update = try parse(file: file.url, from: entry.parsedOffset)
            entry.events += update.events
            entry.parsedOffset += update.consumedBytes
            entry.observedSize = file.size
            entry.modificationTime = file.modificationTime
            entry.prefixGuard = try read(
                file: file.url,
                count: min(Int64(Self.guardLength), entry.parsedOffset)
            )
            store.files[file.key] = entry
            changed = true
        }

        let cutoff = now.addingTimeInterval(-Self.retention).timeIntervalSince1970
        let expired = store.files.filter { ($0.value.modificationTime ?? 0) < cutoff }.keys
        if !expired.isEmpty {
            expired.forEach { store.files.removeValue(forKey: $0) }
            changed = true
        }
        if changed {
            try save(store)
        }

        return files.flatMap { file -> [ActivityInterval] in
            guard let entry = store.files[file.key] else { return [] }
            return Self.intervals(from: entry.events)
                .map { ActivityInterval(start: $0.start, end: $0.end) }
        }
        .filter { $0.end >= since && $0.start <= now }
    }

    static func intervals(from events: [Event]) -> [(start: Date, end: Date)] {
        let ordered = events.sorted {
            if $0.date != $1.date { return $0.date < $1.date }
            return $0.isPrompt && !$1.isPrompt
        }

        var result: [(start: Date, end: Date)] = []
        var segment: (start: Date, end: Date)?

        func close() {
            if let segment, segment.end > segment.start {
                result.append(segment)
            }
            segment = nil
        }

        for event in ordered {
            if event.isPrompt {
                close()
                segment = (event.date, event.date)
            } else if let current = segment,
                      event.date.timeIntervalSince(current.end) <= WeeklyPaceCalculator.idleGap {
                segment = (current.start, max(current.end, event.date))
            } else {
                close()
                segment = (event.date, event.date)
            }
        }
        close()
        return result
    }

    static func event(
        from line: Data,
        wholeFormatter: ISO8601DateFormatter,
        fractionalFormatter: ISO8601DateFormatter
    ) -> Event? {
        guard line.range(of: Data("\"created_at\"".utf8)) != nil,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let timestamp = object["created_at"] as? String else { return nil }
        let source = object["source"] as? String
        let type = object["type"] as? String
        let isPrompt = source == "USER_EXPLICIT" || type == "USER_INPUT"
        guard isPrompt || source == "MODEL" else { return nil }
        guard let date = wholeFormatter.date(from: timestamp)
                ?? fractionalFormatter.date(from: timestamp) else { return nil }
        return Event(date: date, isPrompt: isPrompt)
    }

    private func parse(file: URL, from offset: Int64) throws -> (events: [Event], consumedBytes: Int64) {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.readToEnd() ?? Data()
        let wholeFormatter = ISO8601DateFormatter()
        wholeFormatter.formatOptions = [.withInternetDateTime]
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var events: [Event] = []
        var lineStart = data.startIndex
        var consumed = 0
        for index in data.indices where data[index] == 0x0A {
            if let event = Self.event(
                from: data[lineStart ..< index],
                wholeFormatter: wholeFormatter,
                fractionalFormatter: fractionalFormatter
            ) {
                events.append(event)
            }
            lineStart = data.index(after: index)
            consumed = data.distance(from: data.startIndex, to: lineStart)
        }
        return (events, Int64(consumed))
    }

    private func transcriptFiles(
        modifiedSince since: Date
    ) -> [(url: URL, key: String, size: Int64, modificationTime: TimeInterval?)] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var files: [(url: URL, key: String, size: Int64, modificationTime: TimeInterval?)] = []

        for root in brainRoots {
            guard let conversations = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for conversation in conversations {
                let transcript = conversation
                    .appendingPathComponent(".system_generated", isDirectory: true)
                    .appendingPathComponent("logs", isDirectory: true)
                    .appendingPathComponent("transcript.jsonl")
                guard let values = try? transcript.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true,
                      let modified = values.contentModificationDate,
                      modified >= since else { continue }
                let size = Int64(values.fileSize ?? 0)
                guard size <= Self.maximumSessionFileSize else { continue }
                let key = transcript.standardizedFileURL.path
                files.append((transcript, key, size, modified.timeIntervalSince1970))
            }
        }
        return files.sorted { $0.key < $1.key }
    }

    private func read(file: URL, count: Int64) throws -> Data {
        guard count > 0 else { return Data() }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try handle.read(upToCount: Int(count)) ?? Data()
    }

    private func loadStore() -> Store {
        guard let data = try? Data(contentsOf: cacheURL),
              let store = try? JSONDecoder().decode(Store.self, from: data),
              store.version == Self.formatVersion else {
            return Store(version: Self.formatVersion, files: [:])
        }
        return store
    }

    private func save(_ store: Store) throws {
        try FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(store).write(to: cacheURL, options: .atomic)
    }
}
