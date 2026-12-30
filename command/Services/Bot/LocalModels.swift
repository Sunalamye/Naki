import Foundation
import MiaiCoreML

/// 設定只留穩定識別碼。實際版本、檔名與可選項都由驗簽清單和安裝收據決定。
nonisolated struct LocalModelChoice: Codable, Equatable, Sendable {
    private(set) var sanma: String?
    private(set) var yonma: String?
    var eastOnly = false

    func modelID(is3P: Bool) -> String? { is3P ? sanma : yonma }

    mutating func use(_ verified: MiaiDownload) {
        if verified.variant.players == 3 {
            sanma = verified.modelID
        } else {
            yonma = verified.modelID
        }
    }

    mutating func useBundled(is3P: Bool) {
        if is3P { sanma = nil } else { yonma = nil }
    }

    mutating func removed(_ modelID: String) {
        if sanma == modelID { sanma = nil }
        if yonma == modelID { yonma = nil }
    }

    private static let key = "naki.ai.local-models.v1"
    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return saved
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

@MainActor
struct LocalModelConfiguration {
    let store: MiaiModelStore
    let current: @MainActor () -> LocalModelChoice

    /// 取得路徑與建構 store 不建立目錄，也不載入清單或模型。
    static let appStore: MiaiModelStore? = {
        let root: URL
        if SettingsStore.isTestHost || SettingsStore.standard !== UserDefaults.standard {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        } else {
            guard let support = try? FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: false) else { return nil }
            root = support.appendingPathComponent("Naki", isDirectory: true)
        }
        return try? MiaiModelStore(directory: root.appendingPathComponent("MiaiCoreML", isDirectory: true))
    }()

    static func live(_ settings: SettingsStore) -> Self? {
        appStore.map { store in
            Self(store: store) { [weak settings] in settings?.localModels ?? LocalModelChoice() }
        }
    }

    static func replay(_ choice: LocalModelChoice) -> Self? {
        appStore.map { store in Self(store: store) { choice } }
    }
}

nonisolated enum LocalAnalysisState: Equatable, Sendable {
    case bundled
    case active(String, cpuFallback: Bool)
    case unavailable(String)
    case snapshot(String)
}
