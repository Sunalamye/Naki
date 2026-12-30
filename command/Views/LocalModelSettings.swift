import Darwin
import SwiftUI
import UniformTypeIdentifiers
import MiaiCoreML
import MiaiDownloads
import MiaiReplay

struct LocalModelSettingsBox: View {
    @Environment(\.naki) private var naki
    private enum Panel: String, Identifiable {
        case manage, review
        var id: String { rawValue }
    }
    @State private var panel: Panel?

    var body: some View {
        @Bindable var settings = naki.settings
        GroupBox {
            VStack(alignment: .leading, spacing: PanelLayout.Spacing.s10) {
                modelRow(is3P: false)
                modelRow(is3P: true)
                if settings.localModels.sanma != nil || settings.localModels.yonma != nil {
                    Toggle("Miai 使用東風局規則", isOn: $settings.localModels.eastOnly)
                        .accessibilityIdentifier("miai-east-only")
                    Text("未勾選時使用半莊規則。設定在下一個完整局首或重新複盤時生效。")
                        .foregroundStyle(.secondary).font(.caption)
                }
                ViewThatFits(in: .horizontal) {
                    HStack { actions }
                    VStack(alignment: .leading) { actions }
                }
                Text("已啟用雲端推論時，對局優先使用雲端，本機模型負責接手。牌譜複盤只在本機執行。")
                    .foregroundStyle(.secondary).font(.caption)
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
        .sheet(item: $panel) { screen in
            NavigationStack {
                Group {
                    switch screen {
                    case .manage:
                        if let store = LocalModelConfiguration.appStore {
                            MiaiModelSettings(store: store,
                                modelID: naki.settings.localModels.yonma ?? naki.settings.localModels.sanma ?? "",
                                onUse: { model in
                                    naki.settings.localModels.use(model)
                                    panel = nil
                                }, onRemove: { naki.settings.localModels.removed($0) })
                        } else {
                            Text("無法開啟模型儲存位置，仍可使用內建模型。")
                        }
                    case .review:
                        LocalReviewPanel(choice: naki.settings.localModels)
                    }
                }
                .navigationTitle(screen == .manage ? Text("本機模型") : Text("牌譜複盤"))
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { panel = nil }
                    }
                }
            }
            .appLocale()
            #if os(macOS)
            .frame(minWidth: 480, idealWidth: 540, minHeight: 440, idealHeight: 580)
            #endif
        }
    }

    @ViewBuilder
    private var actions: some View {
        Button("管理與下載模型") { panel = .manage }
            .accessibilityIdentifier("manage-local-models")
        Button("牌譜複盤") { panel = .review }
            .accessibilityIdentifier("local-review")
    }

    private func modelRow(is3P: Bool) -> some View {
        let model = naki.settings.localModels.modelID(is3P: is3P)
        let builtin = is3P ? "AkagiSanma" : "Mortal"
        return HStack {
            Text(is3P ? "三麻" : "四麻")
            Spacer()
            Text(verbatim: model.map { "Miai " + $0 } ?? builtin)
                .fontWeight(.medium)
                .accessibilityIdentifier(is3P ? "active-model-3p" : "active-model-4p")
            if model != nil {
                Button("改用 \(builtin)") { naki.settings.localModels.useBundled(is3P: is3P) }
                    .controlSize(.small)
            }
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
    private(set) var steps = [Step]()
    private(set) var running = false
    private(set) var complete = false
    private(set) var failed = false
    private var epoch: UInt64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    func cancel() {
        epoch &+= 1
        task?.cancel()
        task = nil
        running = false
    }

    func start(url: URL, models: LocalModelConfiguration?, viewer: Int? = nil) {
        cancel()
        let token = epoch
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
                var results = [Step]()
                let output = try await ReplaySupport.run(events: events, limit: 0, source: url.lastPathComponent,
                                                        models: models, viewer: viewer) { index, status, rows in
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

    func waitUntilIdle() async { await task?.value }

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
        try MiaiReplay.validate(data, players: players, viewer: viewer)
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
                .disabled(analysis.running)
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
            if analysis.running {
                ProgressView("正在複盤…")
                Button("取消") { analysis.cancel() }
            } else if analysis.failed || importFailed {
                Text("無法分析這份牌譜。請確認檔案包含完整事件與觀看座位。").foregroundStyle(PanelLayout.danger)
            } else if analysis.complete {
                Section("推薦動作") {
                    ForEach(analysis.steps) { step in
                        VStack(alignment: .leading, spacing: PanelLayout.Spacing.s6) {
                            HStack {
                                Text("第 \(step.id) 行")
                                Spacer()
                                Text(step.status.modelDisplayKey)
                            }.font(.caption).foregroundStyle(.secondary)
                            if case .unavailable = step.status.localAnalysis {
                                Text("本局改用內建模型").font(.caption).foregroundStyle(PanelLayout.warning)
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
            case .failure: importFailed = true
            }
        }
    }

    private func start(_ url: URL) {
        importFailed = false
        analysis.start(url: url, models: .replay(choice), viewer: viewer < 0 ? nil : viewer)
    }
}
