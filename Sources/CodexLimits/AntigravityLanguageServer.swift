import Darwin
import Foundation

/// Asks the Antigravity language server that T3 Code runs for its quota summary.
///
/// Each `antigravity acp` process writes `acp-server-<timestamp>-<pid>.log` in its profile's
/// `antigravity-acp/log` directory, including the random localhost port it serves plain HTTP on.
/// The server answers `RetrieveUserQuotaSummary` with the same data Antigravity shows itself,
/// using its own sign-in, so this never touches Google credentials or Google's endpoints.
/// `GetUserStatus` likewise reports the account's Google AI tier.
struct AntigravityLanguageServer: Sendable {
    nonisolated static var defaultProfilesURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3", isDirectory: true)
            .appendingPathComponent("userdata", isDirectory: true)
            .appendingPathComponent("providers", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
    }

    static let quotaPath = "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"
    static let userStatusPath = "/exa.language_server_pb.LanguageServerService/GetUserStatus"
    private static let maxLogFilesPerProfile = 20
    private static let logHeaderBytes = 64 * 1024

    let profilesURL: URL
    let isAntigravityProcess: @Sendable (Int32) -> Bool

    init(
        profilesURL: URL = AntigravityLanguageServer.defaultProfilesURL,
        isAntigravityProcess: @escaping @Sendable (Int32) -> Bool = { AntigravityLanguageServer.isRunningAntigravity($0) }
    ) {
        self.profilesURL = profilesURL
        self.isAntigravityProcess = isAntigravityProcess
    }

    /// Returns usage windows from the first running server that answers, or nil when none does.
    func fetchWindows() async -> [AntigravityClient.WindowPayload]? {
        await firstAnswer(path: Self.quotaPath, request: "quota") { data in
            let windows = try Self.decodeQuotaSummary(data)
            return windows.isEmpty ? nil : windows
        }
    }

    /// Returns the account's Google AI tier from the first running server that reports one.
    func fetchUserTier() async -> PlanIdentity? {
        await firstAnswer(path: Self.userStatusPath, request: "user status") { data in
            try Self.decodeUserTier(data)
        }
    }

    /// Posts an empty Connect request to each running server, newest first, until `decode` returns a value.
    private func firstAnswer<Value>(
        path: String,
        request requestName: String,
        decode: (Data) throws -> Value?
    ) async -> Value? {
        let ports = discoverPorts()
        guard !ports.isEmpty else { return nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        for port in ports {
            guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            request.httpBody = Data("{}".utf8)
            do {
                let (data, response) = try await session.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                    CodexDiagnostics.record(
                        "Antigravity language server rejected the \(requestName) request",
                        details: "Port: \(port)\nStatus: \(status)\nBody: \(String(decoding: data.prefix(2_000), as: UTF8.self))"
                    )
                    continue
                }
                if let value = try decode(data) { return value }
            } catch {
                CodexDiagnostics.record(
                    "Could not read Antigravity \(requestName) from the language server",
                    details: "Port: \(port)\nError: \(error)"
                )
            }
        }
        return nil
    }

    /// HTTP ports of running Antigravity servers, newest first.
    func discoverPorts() -> [Int] {
        let fileManager = FileManager.default
        guard let profiles = try? fileManager.contentsOfDirectory(
            at: profilesURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var candidates: [(date: Date, pid: Int32, url: URL)] = []
        for profile in profiles {
            let logDirectory = profile
                .appendingPathComponent("antigravity-acp", isDirectory: true)
                .appendingPathComponent("log", isDirectory: true)
            guard let logs = try? fileManager.contentsOfDirectory(
                at: logDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            let entries = logs.compactMap { url -> (date: Date, pid: Int32, url: URL)? in
                guard let pid = Self.processID(fromLogName: url.lastPathComponent) else { return nil }
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return (date, pid, url)
            }
            candidates += entries
                .sorted { $0.date > $1.date }
                .prefix(Self.maxLogFilesPerProfile)
        }

        var ports: [Int] = []
        for candidate in candidates.sorted(by: { $0.date > $1.date })
        where isAntigravityProcess(candidate.pid) {
            guard let handle = try? FileHandle(forReadingFrom: candidate.url) else { continue }
            let header = (try? handle.read(upToCount: Self.logHeaderBytes)) ?? Data()
            try? handle.close()
            if let port = Self.httpPort(inLog: String(decoding: header, as: UTF8.self)),
               !ports.contains(port) {
                ports.append(port)
            }
        }
        return ports
    }

    /// Parses the PID from `acp-server-<date>_<time>-<pid>.log`.
    static func processID(fromLogName name: String) -> Int32? {
        guard name.hasPrefix("acp-server-"), name.hasSuffix(".log") else { return nil }
        let stem = name.dropLast(".log".count)
        guard let dash = stem.lastIndex(of: "-"),
              let pid = Int32(stem[stem.index(after: dash)...]),
              pid > 0 else { return nil }
        return pid
    }

    /// Finds `Language server listening on random port at <port> for HTTP` (not the HTTPS line).
    static func httpPort(inLog text: String) -> Int? {
        let marker = "listening on random port at "
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasSuffix(" for HTTP"),
                  let range = trimmed.range(of: marker) else { continue }
            let rest = trimmed[range.upperBound...]
            if let port = Int(rest.prefix { $0.isNumber }), (1 ... 65_535).contains(port) {
                return port
            }
        }
        return nil
    }

    static func isRunningAntigravity(_ pid: Int32) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let path = String(cString: buffer)
        return (path as NSString).lastPathComponent.lowercased() == "antigravity"
    }

    // MARK: - Decoding

    private struct Envelope: Decodable {
        let response: Summary?
    }

    private struct Summary: Decodable {
        let groups: [Group]?
        let buckets: [Bucket]?
    }

    private struct Group: Decodable {
        let displayName: String?
        let buckets: [Bucket]?
    }

    private struct Bucket: Decodable {
        let bucketId: String
        let window: String?
        let displayName: String?
        let disabled: Bool?
        let remainingFraction: Double?
        let resetTime: String?
    }

    private struct UserStatusEnvelope: Decodable {
        let userStatus: UserStatus?
        let response: UserStatusResponse?
    }

    private struct UserStatusResponse: Decodable {
        let userStatus: UserStatus?
    }

    private struct UserStatus: Decodable {
        let userTier: UserTier?
    }

    private struct UserTier: Decodable {
        let id: String?
        let name: String?
    }

    /// Reads `userStatus.userTier`, such as `g1-ultra-tier` named "Google AI Ultra". The
    /// `planStatus.planInfo` next to it is a legacy IDE plan that reads "Pro" on every tier.
    static func decodeUserTier(_ data: Data) throws -> PlanIdentity? {
        let envelope = try JSONDecoder().decode(UserStatusEnvelope.self, from: data)
        guard let tier = (envelope.userStatus ?? envelope.response?.userStatus)?.userTier else {
            return nil
        }
        let id = tier.id?.trimmingCharacters(in: .whitespaces).nonEmpty
        guard let name = tier.name?.trimmingCharacters(in: .whitespaces).nonEmpty ?? id else {
            return nil
        }
        return PlanIdentity(id: id, name: name)
    }

    /// Converts a quota summary into the window shape T3 Code used to cache.
    static func decodeQuotaSummary(_ data: Data) throws -> [AntigravityClient.WindowPayload] {
        let decoder = JSONDecoder()
        let summary: Summary
        if let wrapped = try decoder.decode(Envelope.self, from: data).response {
            summary = wrapped
        } else {
            summary = try decoder.decode(Summary.self, from: data)
        }

        let groups: [Group]
        if let grouped = summary.groups, grouped.contains(where: { !($0.buckets ?? []).isEmpty }) {
            groups = grouped
        } else {
            groups = [Group(displayName: nil, buckets: summary.buckets)]
        }

        var windows: [String: AntigravityClient.WindowPayload] = [:]
        var order: [String] = []
        for group in groups {
            for bucket in group.buckets ?? [] where bucket.disabled != true {
                guard let remaining = bucket.remainingFraction, remaining.isFinite else { continue }
                let family: String = if bucket.bucketId.hasPrefix("gemini-") {
                    "Gemini"
                } else if bucket.bucketId.hasPrefix("3p-") {
                    "Claude & GPT (shared)"
                } else {
                    group.displayName?.trimmingCharacters(in: .whitespaces).nonEmpty ?? bucket.bucketId
                }
                let weekly = bucket.window == "weekly"
                let session = bucket.window == "5h"
                let period = weekly ? "Weekly"
                    : session ? "5-hour"
                    : bucket.displayName?.trimmingCharacters(in: .whitespaces).nonEmpty ?? "Quota"
                let window = AntigravityClient.WindowPayload(
                    id: bucket.bucketId,
                    label: "\(family) · \(period)",
                    kind: weekly ? "weekly" : session ? "session" : "other",
                    usedPercent: (1 - min(max(remaining, 0), 1)) * 100,
                    resetsAt: bucket.resetTime,
                    windowDurationMins: weekly ? 7 * 24 * 60 : session ? 5 * 60 : nil
                )
                if let previous = windows[window.id] {
                    if window.usedPercent > previous.usedPercent { windows[window.id] = window }
                } else {
                    windows[window.id] = window
                    order.append(window.id)
                }
            }
        }
        return order.compactMap { windows[$0] }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
