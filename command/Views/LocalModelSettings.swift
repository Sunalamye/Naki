import Darwin
import SwiftUI
import UniformTypeIdentifiers
import MiaiCoreML
import MiaiDownloads
import MiaiReplay

extension MiaiHardware {
    var label: LocalizedStringKey {
        switch self {
        case .all: "自動"
        case .cpuOnly: "僅 CPU"
        case .cpuAndGPU: "CPU 與 GPU"
        }
    }
}

extension MatchLength {
    var label: LocalizedStringKey { self == .east ? "東風" : "半莊" }
}

struct MatchLengthPrompt: View {
    let choose: (MatchLength) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: PanelLayout.Spacing.s6) {
            Text("無法辨識賽制，請為本場暫時指定。").font(.caption)
            HStack {
                ForEach(MatchLength.allCases, id: \.self) { length in
                    Button(length.label) { choose(length) }
                        .accessibilityIdentifier("match-length-" + length.rawValue)
                }
            }
        }
    }
}

enum ModelMenuItem: Hashable {
    case builtin, installed(String), manage
}

struct LocalModelSettingsBox: View {
    @Environment(\.naki) private var naki
    @State private var reviewing = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: PanelLayout.Spacing.s10) {
                if let store = LocalModelConfiguration.appStore {
                    LocalModelPicker(store: store)
                } else {
                    Text("無法開啟模型儲存位置，仍可使用內建模型。")
                }
                Divider()
                Button { reviewing = true } label: {
                    Label("牌譜複盤", systemImage: "clock.arrow.circlepath")
                }
                .accessibilityIdentifier("local-review")
                Text("依對局自動辨識東風或半莊。無法辨識時才需指定本場賽制。")
                    .foregroundStyle(.secondary).font(.caption)
                if naki.settings.cloudInferenceEnabled {
                    Text("已啟用雲端推論時，對局優先使用雲端，本機模型負責接手。牌譜複盤只在本機執行。")
                        .foregroundStyle(.secondary).font(.caption)
                }
                DisclosureGroup("內建模型來源與授權") {
                    VStack(alignment: .leading) {
                        Link("Mortal · AGPL-3.0", destination: URL(string: "https://github.com/Equim-chan/Mortal")!)
                        Link("MortalSwift · AGPL-3.0", destination: URL(string: "https://github.com/Sunalamye/MortalSwift/blob/v0.6.0/LICENSE")!)
                        Link("AkagiSanma · Apache 2.0", destination: URL(string: "https://github.com/Sunalamye/MortalSwift/blob/v0.6.0/Sources/AkagiSanma/LICENSE-Akagi.txt")!)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("本機模型", systemImage: "cpu")
        }
        .accessibilityIdentifier("local-models")
        .sheet(isPresented: $reviewing) {
            NavigationStack {
                LocalReviewPanel(choice: naki.settings.localModels)
                    .navigationTitle("牌譜複盤")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { reviewing = false }
                        }
                    }
            }
            .appLocale()
            #if os(macOS)
            .frame(minWidth: 520, idealWidth: 600, minHeight: 520, idealHeight: 620)
            #endif
        }
    }
}

@MainActor
@Observable
final class LocalModelSelection {
    private(set) var verifying: String?
    var isVerifying: Bool { verifying != nil }
    private(set) var failed = false
    @ObservationIgnored private var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        task = nil
        verifying = nil
        failed = false
    }

    func select(_ item: ModelMenuItem, is3P: Bool, library: MiaiLibrary, settings: SettingsStore) {
        cancel()
        switch item {
        case .builtin:
            settings.localModels.useBundled(is3P: is3P)
        case .manage:
            return
        case .installed(let id):
            guard let candidate = library.installed(players: is3P ? 3 : 4).first(where: { $0.modelID == id }) else {
                failed = true
                return
            }
            let previous = settings.localModels.modelID(is3P: is3P)
            verifying = id
            task = Task { [weak self] in
                defer {
                    if !Task.isCancelled {
                        self?.verifying = nil
                        self?.task = nil
                    }
                }
                do {
                    let verified = try await library.verifySelection(candidate)
                    guard !Task.isCancelled, self != nil,
                          previous == settings.localModels.modelID(is3P: is3P) else { return }
                    settings.localModels.use(verified)
                } catch MiaiError.unreadablePreferences {
                    // MiaiPreferenceNotice owns the repair action and backup location.
                    return
                } catch {
                    if !Task.isCancelled { self?.failed = true }
                }
            }
        }
    }

    func showsProgress(inspecting: Bool) -> Bool {
        inspecting || isVerifying
    }

    func waitUntilIdle() async { await task?.value }
}

private struct LocalModelPicker: View {
    @Environment(\.naki) private var naki
    @StateObject private var library: MiaiLibrary
    @State private var selection = LocalModelSelection()
    @State private var managing = false

    init(store: MiaiModelStore) {
        _library = StateObject(wrappedValue: MiaiLibrary(store: store))
    }

    private var preferred: Set<String> {
        let saved = naki.settings.localModels
        return Set([saved.yonma, saved.sanma].compactMap { $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PanelLayout.Spacing.s10) {
            modelRow(is3P: false)
            modelRow(is3P: true)
            LabeledContent("運算裝置") {
                Picker("運算裝置", selection: Binding(get: { library.preferences.hardware }, set: { library.change($0) })) {
                    ForEach(MiaiHardware.allCases, id: \.self) { device in
                        Text(device.label).tag(device)
                    }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
                .disabled(selection.isVerifying)
                .accessibilityIdentifier("miai-hardware")
            }
            Text("運算裝置適用於 Miai。變更模型或裝置後，從下一局或下一次複盤生效。")
                .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
            MiaiPreferenceNotice(library: library)
                .font(.caption).disabled(selection.isVerifying)
            if selection.failed {
                Text("無法載入模型，已保留原本的選擇。請到模型管理檢查。")
                    .font(.caption).foregroundStyle(PanelLayout.danger)
            }
            HStack {
                Button { managing = true } label: {
                    Label("模型管理", systemImage: "square.and.arrow.down")
                }
                .disabled(selection.isVerifying)
                .accessibilityIdentifier("manage-local-models")
                Spacer()
                if selection.showsProgress(inspecting: library.inspecting) {
                    ProgressView().controlSize(.small)
                }
                Text("已下載 \(library.installedCount) 個")
                    .foregroundStyle(.secondary).font(.callout)
                    .accessibilityIdentifier("installed-model-count")
            }
        }
        .onDisappear { selection.cancel() }
        .sheet(isPresented: $managing) {
            NavigationStack {
                MiaiModelSettings(library: library, preferred: preferred,
                    loaded: naki.store.botStatus.localAnalysis.downloaded?.info,
                    onRemove: { naki.settings.localModels.removed($0) })
                    .navigationTitle("模型管理")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { managing = false }
                        }
                    }
            }
            .appLocale()
            #if os(macOS)
            .frame(minWidth: 550, idealWidth: 600, minHeight: 610, idealHeight: 690)
            #endif
        }
    }

    private func modelRow(is3P: Bool) -> some View {
        let id = naki.settings.localModels.modelID(is3P: is3P)
        let installed = library.installed(players: is3P ? 3 : 4)
        let builtin = LoadedModel.builtin(is3P: is3P).info
        let key: LocalizedStringKey = is3P ? "三麻" : "四麻"
        let value = Binding<ModelMenuItem>(
            get: { id.map(ModelMenuItem.installed) ?? .builtin },
            set: { item in
                if item == .manage { managing = true }
                else { selection.select(item, is3P: is3P, library: library, settings: naki.settings) }
            })
        return LabeledContent(key) {
            Picker(key, selection: value) {
                Text("\(builtin.displayName)（內建）").tag(ModelMenuItem.builtin)
                if let id, !installed.contains(where: { $0.modelID == id }) {
                    if library.inspecting {
                        Text("正在驗證模型…").tag(ModelMenuItem.installed(id)).disabled(true)
                    } else {
                        Text("\(id)（無法使用）").tag(ModelMenuItem.installed(id)).disabled(true)
                    }
                }
                ForEach(installed) { entry in
                    Text(verbatim: entry.info.title).tag(ModelMenuItem.installed(entry.modelID))
                        .disabled(library.working(entry.modelID))
                }
                Divider()
                Text("管理與下載模型…").tag(ModelMenuItem.manage)
            }
            .labelsHidden().pickerStyle(.menu).fixedSize(horizontal: false, vertical: true)
            .disabled(selection.isVerifying)
            .accessibilityIdentifier(is3P ? "active-model-3p" : "active-model-4p")
        }
    }
}

@MainActor
@Observable
final class LocalReview {
    struct Step: Identifiable {
        let id: Int
        let status: BotStatus
        let rows: [Recommendation]
    }
    private struct Input {
        let events: [[String: Any]]
        let source: String
        let models: LocalModelConfiguration?
        let viewer: Int?
    }
    private var pending: Input?
    var lengthPrompt: UInt64? { pending == nil ? nil : epoch }
    var needsLength: Bool { lengthPrompt != nil }
    private(set) var matchLength: MatchLength?
    private(set) var steps = [Step]()
    private(set) var running = false
    private(set) var complete = false
    private(set) var failed = false
    private var epoch: UInt64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    func cancel() {
        epoch &+= 1
        pending = nil
        task?.cancel()
        task = nil
        running = false
    }

    func start(url: URL, models: LocalModelConfiguration?, viewer: Int? = nil) {
        cancel()
        let token = epoch
        matchLength = nil
        running = true
        failed = false
        complete = false
        steps = []
        task = Task { [weak self] in
            do {
                let data = try await Self.read(url, viewer: viewer)
                try Task.checkCancellation()
                let events = try GameRecorder.decode(data)
                guard events.first?["type"] as? String == "start_game",
                      events.last?["type"] as? String == "end_game" else { throw NativeBotError.invalidEvent }
                guard let self, self.epoch == token, let opening = events.first else { return }
                let length = try ReplaySupport.recordedRule(in: events)
                let three = (opening["is3P"] as? Bool) ?? ((opening["names"] as? [String])?.count == 3)
                let input = Input(events: events, source: url.lastPathComponent, models: models, viewer: viewer)
                if length == nil, models?.current().modelID(is3P: three) != nil {
                    self.pending = input
                    self.running = false
                    self.task = nil
                } else {
                    self.analyze(input, length: length)
                }
            } catch {
                guard let self, self.epoch == token else { return }
                self.running = false
                self.failed = true
                self.task = nil
            }
        }
    }

    /// A prompt belongs to a single validated snapshot. A replacement file
    /// with the same URL must never inherit the user's answer.
    func specifyLength(_ length: MatchLength, for prompt: UInt64) {
        guard prompt == epoch, let pending else { return }
        self.pending = nil
        analyze(pending, length: length)
    }

    private func analyze(_ input: Input, length: MatchLength?) {
        let token = epoch
        running = true
        matchLength = length
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                var results = [Step]()
                let output = try await ReplaySupport.run(events: input.events, limit: 0, source: input.source,
                    models: input.models, viewer: input.viewer, length: length) { index, status, rows in
                    results.append(Step(id: index + 1, status: status, rows: rows))
                }
                try Task.checkCancellation()
                guard let summary = output as? [String: Any], let errors = summary["errors"] as? [[String: Any]],
                      errors.isEmpty, !results.isEmpty else { throw NativeBotError.invalidEvent }
                guard let self, self.epoch == token else { return }
                self.steps = results
                self.complete = true
            } catch {
                guard let self, self.epoch == token else { return }
                self.failed = true
            }
            self?.running = false
            self?.task = nil
        }
    }

    func waitUntilIdle() async {
        // One file read may install one analysis task. Do not follow a later request.
        let request = epoch
        await task?.value
        if request == epoch { await task?.value }
    }

    @concurrent nonisolated static func read(_ url: URL, viewer: Int?) async throws -> Data {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        // URL metadata can outlive an atomic save. Inspect the descriptor we actually read.
        // Reject links at open time and avoid blocking if the file is swapped for a FIFO.
        let fd = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        guard let size = Int(exactly: info.st_size), size >= 0, size <= 32 * 1024 * 1024 else {
            throw CocoaError(.fileReadTooLarge)
        }
        guard let data = try handle.read(upToCount: size + 1), data.count == size else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try Task.checkCancellation()
        let first = data.prefix { $0 != 10 }
        guard let start = try JSONSerialization.jsonObject(with: first) as? [String: Any] else {
            throw NativeBotError.invalidEvent
        }
        let players = (start["is3P"] as? Bool).map { $0 ? 3 : 4 } ?? (start["names"] as? [String])?.count
        guard let players else { throw NativeBotError.invalidEvent }
        do {
            try MiaiReplay.validate(data, players: players, viewer: viewer)
        } catch ReplayError.unsupportedSnapshot {
            let rows = try GameRecorder.decode(data)
            // A supplied viewer is also checked against the recorded seat by
            // validateForHost. Only infer a seat when the caller did not supply one.
            guard let seat = viewer ?? RoundSnapshot.integer(start["id"]) else {
                throw NativeBotError.invalidEvent
            }
            try ReplaySnapshot.validate(rows, players: players, seat: seat, data: data)
        }
        return data
    }
}

private struct LocalReviewPanel: View {
    let choice: LocalModelChoice
    @Environment(\.naki) private var naki
    @State private var analysis = LocalReview()
    @State private var importing = false
    @State private var importFailed = false
    @State private var recent = [URL]()
    @State private var viewer = -1

    var body: some View {
        List {
            Section {
                Picker("觀看座位", selection: $viewer) {
                    Text("使用牌譜設定").tag(-1)
                    ForEach(0..<4, id: \.self) { seat in Text("座位 \(seat)").tag(seat) }
                }
                .disabled(analysis.running || analysis.needsLength)
                .accessibilityIdentifier("review-viewer")
                Button("選擇 MJAI 牌譜檔案") { importing = true }
                    .accessibilityIdentifier("open-review-file")
                ForEach(recent, id: \.self) { url in
                    Button(url.lastPathComponent) { start(url) }
                }
            } header: {
                Text("本機牌譜")
            } footer: {
                Text("選擇 32 MB 以內的完整 .mjai.jsonl 牌譜。舊牌譜缺少 id 時，請先選擇觀看座位。複盤只在本機執行。")
            }
            if let prompt = analysis.lengthPrompt {
                MatchLengthPrompt { analysis.specifyLength($0, for: prompt) }
                Button("取消") {
                    if analysis.lengthPrompt == prompt { analysis.cancel() }
                }
            } else if analysis.running {
                ProgressView("正在複盤…")
                Button("取消") { analysis.cancel() }
            } else if analysis.failed || importFailed {
                Text("無法分析這份牌譜。請確認檔案包含完整事件與觀看座位。").foregroundStyle(PanelLayout.danger)
            } else if analysis.complete {
                if let length = analysis.matchLength {
                    LabeledContent("賽制") { Text(length.label) }
                }
                Section("推薦動作") {
                    ForEach(analysis.steps) { step in
                        VStack(alignment: .leading, spacing: PanelLayout.Spacing.s6) {
                            HStack {
                                Text("第 \(step.id) 行")
                                Spacer()
                                if let title = step.status.actualTitle {
                                    Text(verbatim: title)
                                } else { Text(step.status.modelDisplayKey) }
                            }.font(.caption).foregroundStyle(.secondary)
                            switch step.status.localAnalysis {
                            case .unavailable, .snapshot:
                                Text("本局改用內建模型").font(.caption).foregroundStyle(PanelLayout.warning)
                            default: EmptyView()
                            }
                            ForEach(step.rows.prefix(3)) { row in
                                HStack {
                                    Text(row.displayLabelKey)
                                    if let detail = row.detail { Text(verbatim: detail).font(.caption) }
                                    Spacer()
                                    Text(verbatim: row.percentageString).monospacedDigit()
                                }
                            }
                        }.padding(.vertical, PanelLayout.Spacing.s4)
                    }
                }
            }
        }
        .onAppear {
            let directory = naki.logManager.logDirectory.appendingPathComponent("games", isDirectory: true)
            recent = GameRecorder.recordedGames(in: directory).reversed().prefix(10)
                .map { directory.appendingPathComponent($0) }
        }
        .onDisappear { analysis.cancel() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): start(url)
            case .failure: analysis.cancel(); importFailed = true
            }
        }
    }

    private func start(_ url: URL) {
        importFailed = false
        analysis.start(url: url, models: .replay(choice), viewer: viewer < 0 ? nil : viewer)
    }
}
