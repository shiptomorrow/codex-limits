import Combine
import Foundation

enum UsageProvider: String, CaseIterable, Identifiable, Sendable {
    case codex
    case claude
    case antigravity

    static let preferenceKey = "usageProvider"

    static var current: UsageProvider {
        UserDefaults.standard.string(forKey: preferenceKey)
            .flatMap(UsageProvider.init(rawValue:)) ?? .codex
    }

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .antigravity: "Antigravity"
        }
    }

    /// Limit ID of the provider's main usage limit in `UsageSnapshot`.
    var mainLimitID: String { rawValue }

    /// Codex keeps the original, unsuffixed storage so existing history survives.
    func storageKey(_ base: String) -> String {
        self == .codex ? base : "\(base)-\(rawValue)"
    }
}

@MainActor
protocol UsageClient: AnyObject {
    func fetch() async throws -> UsageSnapshot
    func shutdown()
    /// When set, the service asked to be polled again at this time instead of on the regular interval.
    var retryAt: Date? { get }
}

extension CodexClient: UsageClient {
    var retryAt: Date? { nil }
}

/// The service and, for Claude, the account that a monitor or switcher segment represents.
struct UsageSourceSelection: Hashable, Identifiable, Sendable {
    let provider: UsageProvider
    let claudeAccount: ClaudeAccount

    var id: String {
        provider == .claude ? "claude:\(claudeAccount.id)" : provider.rawValue
    }

    @MainActor static var current: UsageSourceSelection {
        let provider = UsageProvider.current
        return UsageSourceSelection(
            provider: provider,
            claudeAccount: provider == .claude ? .current : .default
        )
    }

    @MainActor init(monitor: UsageMonitor) {
        self.init(provider: monitor.provider, claudeAccount: monitor.claudeAccount)
    }

    init(provider: UsageProvider, claudeAccount: ClaudeAccount = .default) {
        self.provider = provider
        self.claudeAccount = provider == .claude ? claudeAccount : .default
    }

    init?(id: String) {
        if id == UsageProvider.codex.rawValue {
            self.init(provider: .codex)
        } else if id == UsageProvider.antigravity.rawValue {
            self.init(provider: .antigravity)
        } else if id.hasPrefix("claude:") {
            let path = String(id.dropFirst("claude:".count))
            let account = path.isEmpty ? ClaudeAccount.default : ClaudeAccount(configDirectory: path)
            self.init(provider: .claude, claudeAccount: account)
        } else {
            return nil
        }
    }

    static func select(_ selection: UsageSourceSelection) {
        let defaults = UserDefaults.standard
        if selection.provider == .claude {
            // Update the Claude account before switching provider so observers see one atomic selection.
            ClaudeAccount.select(selection.claudeAccount)
        }
        defaults.set(selection.provider.rawValue, forKey: UsageProvider.preferenceKey)
    }
}

struct UsageSourceOption: Hashable, Identifiable, Sendable {
    let selection: UsageSourceSelection
    let label: String
    let help: String

    var id: String { selection.id }

    /// Every selectable source on this Mac in its default order.
    static func availableOptions(claudeOptions: [ClaudeAccountOption]) -> [UsageSourceOption] {
        var options = claudeOptions.map { option in
            UsageSourceOption(
                selection: UsageSourceSelection(provider: .claude, claudeAccount: option.account),
                label: option.label,
                help: option.help
            )
        }
        options.append(UsageSourceOption(
            selection: UsageSourceSelection(provider: .antigravity),
            label: UsageProvider.antigravity.displayName,
            help: "T3 Code cache (~/.t3/caches/antigravity.json)"
        ))
        options.append(UsageSourceOption(
            selection: UsageSourceSelection(provider: .codex),
            label: UsageProvider.codex.displayName,
            help: "Codex CLI"
        ))
        return options
    }

    /// Orders `available` according to saved `orderIDs`, appending any newly discovered sources at the end.
    static func ordered(
        _ available: [UsageSourceOption],
        orderIDs: [String]
    ) -> [UsageSourceOption] {
        let byID = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })
        var result: [UsageSourceOption] = []
        var seen: Set<String> = []
        for id in orderIDs {
            guard let option = byID[id], seen.insert(id).inserted else { continue }
            result.append(option)
        }
        for option in available where seen.insert(option.id).inserted {
            result.append(option)
        }
        return result
    }

    /// Resolves the enabled sources in display order, migrating from older provider preferences if needed.
    static func enabledOptions(
        available: [UsageSourceOption],
        orderIDs: [String],
        savedEnabledIDs: [String]?,
        legacyActive: UsageSourceSelection,
        legacyShowsBothClaudeAccounts: Bool,
        legacyShowsAntigravityAlongsideClaude: Bool,
        hasAntigravityCache: Bool
    ) -> [UsageSourceOption] {
        let orderedAvailable = ordered(available, orderIDs: orderIDs)
        guard !orderedAvailable.isEmpty else { return [] }

        if let savedEnabledIDs {
            let enabledSet = Set(savedEnabledIDs)
            let matched = orderedAvailable.filter { enabledSet.contains($0.id) }
            if !matched.isEmpty {
                return matched
            }
            return [orderedAvailable[0]]
        }

        // First launch on unified sources: preserve the user's previous active provider and side-by-side setup.
        var migrated: Set<String> = [legacyActive.id]
        if legacyActive.provider == .claude || legacyActive.provider == .antigravity {
            let claudeIDs = orderedAvailable
                .filter { $0.selection.provider == .claude }
                .map(\.id)
            if legacyActive.provider == .claude, legacyShowsBothClaudeAccounts, claudeIDs.count == 2 {
                migrated.formUnion(claudeIDs)
            }
            if legacyShowsAntigravityAlongsideClaude, hasAntigravityCache {
                migrated.insert(UsageSourceSelection(provider: .antigravity).id)
                if legacyActive.provider == .antigravity {
                    if legacyShowsBothClaudeAccounts, claudeIDs.count == 2 {
                        migrated.formUnion(claudeIDs)
                    } else if let firstClaude = claudeIDs.first {
                        migrated.insert(firstClaude)
                    }
                }
            }
        }
        let matched = orderedAvailable.filter { migrated.contains($0.id) }
        return matched.isEmpty ? [orderedAvailable[0]] : matched
    }

    /// Sources shown side by side in the menu bar, or nil for a single-source item.
    static func menuBarSources(
        enabled: [UsageSourceOption],
        showsAllEnabled: Bool
    ) -> [UsageSourceSelection]? {
        guard showsAllEnabled, enabled.count > 1 else { return nil }
        return enabled.map(\.selection)
    }
}

enum UsageSourcePreferences {
    static let enabledIDsKey = "enabledUsageSources"
    static let orderIDsKey = "usageSourceOrder"
    static let showsAllInMenuBarKey = "menuBarShowsAllEnabledSources"

    static var showsAllInMenuBar: Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: showsAllInMenuBarKey) != nil {
            return defaults.bool(forKey: showsAllInMenuBarKey)
        }
        if defaults.object(forKey: StatusItemPreferences.showsBothClaudeAccountsKey) != nil {
            return defaults.bool(forKey: StatusItemPreferences.showsBothClaudeAccountsKey)
        }
        return true
    }

    static func orderedOptions(
        claudeOptions: [ClaudeAccountOption]
    ) -> [UsageSourceOption] {
        let available = UsageSourceOption.availableOptions(claudeOptions: claudeOptions)
        let orderIDs = UserDefaults.standard.stringArray(forKey: orderIDsKey) ?? []
        return UsageSourceOption.ordered(available, orderIDs: orderIDs)
    }

    @MainActor
    static func enabledOptions(
        claudeOptions: [ClaudeAccountOption]
    ) -> [UsageSourceOption] {
        let defaults = UserDefaults.standard
        let available = UsageSourceOption.availableOptions(claudeOptions: claudeOptions)
        let orderIDs = defaults.stringArray(forKey: orderIDsKey) ?? []
        let savedEnabledIDs = defaults.stringArray(forKey: enabledIDsKey)
        return UsageSourceOption.enabledOptions(
            available: available,
            orderIDs: orderIDs,
            savedEnabledIDs: savedEnabledIDs,
            legacyActive: UsageSourceSelection.current,
            legacyShowsBothClaudeAccounts: StatusItemPreferences.showsBothClaudeAccounts,
            legacyShowsAntigravityAlongsideClaude: StatusItemPreferences.showsAntigravityAlongsideClaude,
            hasAntigravityCache: AntigravityClient.isCacheAvailable
        )
    }

    @MainActor
    static func setEnabled(
        _ enabled: Bool,
        for selection: UsageSourceSelection,
        claudeOptions: [ClaudeAccountOption]
    ) {
        let ordered = orderedOptions(claudeOptions: claudeOptions)
        var currentEnabled = Set(enabledOptions(claudeOptions: claudeOptions).map(\.id))
        if enabled {
            currentEnabled.insert(selection.id)
        } else {
            guard currentEnabled.count > 1 else { return }
            currentEnabled.remove(selection.id)
        }
        let nextEnabled = ordered.map(\.id).filter { currentEnabled.contains($0) }
        guard !nextEnabled.isEmpty else { return }

        let defaults = UserDefaults.standard
        defaults.set(ordered.map(\.id), forKey: orderIDsKey)
        defaults.set(nextEnabled, forKey: enabledIDsKey)

        if !enabled, UsageSourceSelection.current == selection,
           let fallback = nextEnabled.first.flatMap(UsageSourceSelection.init(id:)) {
            UsageSourceSelection.select(fallback)
        }
    }

    @MainActor
    static func move(
        _ selection: UsageSourceSelection,
        by offset: Int,
        claudeOptions: [ClaudeAccountOption]
    ) {
        var orderedIDs = orderedOptions(claudeOptions: claudeOptions).map(\.id)
        guard let index = orderedIDs.firstIndex(of: selection.id) else { return }
        let destination = index + offset
        guard orderedIDs.indices.contains(destination) else { return }
        orderedIDs.swapAt(index, destination)

        let enabledSet = Set(enabledOptions(claudeOptions: claudeOptions).map(\.id))
        let nextEnabled = orderedIDs.filter { enabledSet.contains($0) }

        let defaults = UserDefaults.standard
        defaults.set(orderedIDs, forKey: orderIDsKey)
        defaults.set(nextEnabled, forKey: enabledIDsKey)
    }
}

/// Shared reactive view of available, ordered, and enabled sources across the menu bar, popover, and Settings.
@MainActor
final class UsageSourcesStore: ObservableObject {
    static let shared = UsageSourcesStore()

    @Published private(set) var orderedOptions: [UsageSourceOption] = []
    @Published private(set) var enabledOptions: [UsageSourceOption] = []

    private var claudeCancellable: AnyObject?

    private init() {
        refresh()
        claudeCancellable = ClaudeAccountStore.shared.$options
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.refresh()
            }
    }

    var enabledIDs: Set<String> {
        Set(enabledOptions.map(\.id))
    }

    func refresh() {
        let claudeOptions = ClaudeAccountStore.shared.options
        let nextOrdered = UsageSourcePreferences.orderedOptions(claudeOptions: claudeOptions)
        let nextEnabled = UsageSourcePreferences.enabledOptions(claudeOptions: claudeOptions)
        if nextOrdered != orderedOptions {
            orderedOptions = nextOrdered
        }
        if nextEnabled != enabledOptions {
            enabledOptions = nextEnabled
        }
    }

    func setEnabled(_ enabled: Bool, for selection: UsageSourceSelection) {
        UsageSourcePreferences.setEnabled(
            enabled,
            for: selection,
            claudeOptions: ClaudeAccountStore.shared.options
        )
        refresh()
    }

    func move(_ selection: UsageSourceSelection, by offset: Int) {
        UsageSourcePreferences.move(
            selection,
            by: offset,
            claudeOptions: ClaudeAccountStore.shared.options
        )
        refresh()
    }
}
