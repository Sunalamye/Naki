import Foundation
import MiaiCoreML

/// 設定只留穩定識別碼。實際版本、檔名與可選項都由驗簽清單和安裝收據決定。
nonisolated struct LocalModelChoice: Codable, Equatable, Sendable {
    private(set) var sanma: String?
    private(set) var yonma: String?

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
        if sanma == nil && yonma == nil {
            defaults.removeObject(forKey: Self.key)
            return
        }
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

/// Details are captured after the prediction, including runtime fallback.
nonisolated struct LoadedModel: Equatable, Sendable {
    let info: MiaiModelInfo
    let requested: MiaiHardware
    let configured: MiaiHardware
    var cpuFallback: Bool { requested != configured && configured == .cpuOnly }

    init(info: MiaiModelInfo, requested: MiaiHardware, configured: MiaiHardware) {
        self.info = info
        self.requested = requested
        self.configured = configured
    }

    init(_ model: MiaiModel) {
        self.init(info: model.descriptor.info, requested: model.requestedHardware,
                  configured: model.configuredHardware)
    }

    /// The two built-in engines expose a package version, not an upstream weight version.
    static func builtin(is3P: Bool) -> Self {
        let version = "0.6.0"
        let name = is3P ? "AkagiSanma" : "Mortal"
        let hardware: MiaiHardware = is3P ? .cpuOnly : .all
        let origin = URL(string: "https://github.com/Sunalamye/MortalSwift/tree/v" + version)!
        let info = MiaiModelInfo(modelID: is3P ? "akagi-sanma-bc" : "mortal", displayName: name,
            version: "MortalSwift " + version, players: is3P ? 3 : 4, source: .init(name: "MortalSwift", url: origin))
        return Self(info: info, requested: hardware, configured: hardware)
    }
}

nonisolated enum LocalAnalysisState: Equatable, Sendable {
    /// A standby engine can exist before any round has chosen its actual model.
    case waitingForRound
    case bundled
    case active(LoadedModel)
    case needsLength(String)
    case unavailable(String)
    case snapshot(String)

    var downloaded: LoadedModel? {
        if case .active(let model) = self { return model }
        return nil
    }
}

nonisolated enum InferenceOrigin: Equatable, Sendable {
    case local(LoadedModel)
    case cloud(model: String, host: String?)

    var name: String {
        switch self {
        case .local(let model): return model.info.displayName
        case .cloud(let name, _): return name
        }
    }

    var title: String {
        switch self {
        case .local(let model): return model.info.title
        case .cloud(let name, _): return name
        }
    }

    static func capture(source: String, host: String?, loaded: LoadedModel?) -> Self? {
        if source.hasPrefix(DecisionSource.cloudPrefix) {
            return .cloud(model: String(source.dropFirst(DecisionSource.cloudPrefix.count)), host: host)
        }
        return loaded.map(Self.local)
    }
}
