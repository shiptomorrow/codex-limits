import Foundation

/// A plan or tier a service reports for one account.
struct PlanIdentity: Equatable, Sendable {
    /// The service's stable identifier, such as `claude_max_20x` or `g1-ultra-tier`.
    let id: String?
    let name: String
}

struct PlanChange: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// The first plan this app saw for the account. The account may have had it for longer.
        case firstSeen
        /// The service reported a different plan than the entry before it.
        case changed
        /// Entered by hand, such as a purchase time from a receipt.
        case manual
    }

    let date: Date
    let planID: String?
    let planName: String
    let kind: Kind
    var note: String? = nil

    /// Compares by ID when both sides have one, since names can change without the plan changing.
    func matches(_ plan: PlanIdentity) -> Bool {
        if let planID, let id = plan.id { return planID == id }
        return planName == plan.name
    }
}

/// A dated log of the plan each account reports, kept as one human-editable JSON file
/// per service and account. Entries are only added when the plan differs from the latest one,
/// and hand-written `manual` entries are kept.
@MainActor
final class PlanHistory {
    private struct Store: Codable {
        var version = 1
        var changes: [PlanChange]
    }

    let fileURL: URL
    private(set) var changes: [PlanChange]
    /// Set when the file exists but can't be read, so it's left alone until the next launch.
    private var isUnreadable: Bool

    init(fileURL: URL) {
        self.fileURL = fileURL
        let stored = Self.load(from: fileURL)
        changes = stored ?? []
        isUnreadable = stored == nil
    }

    var latest: PlanChange? { changes.last }

    /// Adds an entry when `plan` differs from the latest one. Returns whether it added one.
    /// A reading older than the latest entry is ignored: it can't show a change after that entry,
    /// and appending it would sort it before the latest, so the next reading would add it again.
    @discardableResult
    func record(_ plan: PlanIdentity, at date: Date) -> Bool {
        guard !isUnreadable,
              latest?.matches(plan) != true,
              latest.map({ date >= $0.date }) ?? true else { return false }
        // Pick up hand edits made while the app was running before deciding to write,
        // and never overwrite a file that couldn't be read.
        guard let stored = Self.load(from: fileURL) else {
            isUnreadable = true
            return false
        }
        changes = stored
        if let latest, latest.matches(plan) || date < latest.date { return false }

        let updated = changes + [PlanChange(
            date: date,
            planID: plan.id,
            planName: plan.name,
            kind: changes.isEmpty ? .firstSeen : .changed
        )]
        // Only keep the entry once it's on disk, so a failed write is retried next time.
        guard save(updated) else { return false }
        changes = updated
        return true
    }

    /// The saved entries, oldest first: empty when there's no file, nil when it can't be read.
    nonisolated static func load(from url: URL) -> [PlanChange]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try decoder.decode(Store.self, from: data).changes.sorted { $0.date < $1.date }
        } catch {
            CodexDiagnostics.record(
                "Could not read plan history",
                details: "Path: \(url.path)\nError: \(error)"
            )
            return nil
        }
    }

    private func save(_ changes: [PlanChange]) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Self.encoder.encode(Store(changes: changes)).write(to: fileURL, options: .atomic)
            return true
        } catch {
            CodexDiagnostics.record(
                "Could not save plan history",
                details: "Path: \(fileURL.path)\nError: \(error)"
            )
            return false
        }
    }

    nonisolated private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    nonisolated private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
