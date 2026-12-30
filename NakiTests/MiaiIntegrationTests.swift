import XCTest
import SwiftUI
import MiaiCoreML
import MiaiReplay
@testable import MiaiDownloads
import MCPKit
@testable import Naki

@MainActor
final class MiaiIntegrationTests: XCTestCase {
    private final class Selection {
        var value = LocalModelChoice()
    }

    private var fs: FileManager { .default }

    private func store() throws -> MiaiModelStore {
        guard let folder = ProcessInfo.processInfo.environment["NAKI_MIAI_FIXTURE_DIR"] else {
            throw XCTSkip("Supply NAKI_MIAI_FIXTURE_DIR with the three installed, signed models")
        }
        let dir = URL(fileURLWithPath: folder).resolvingSymlinksInPath()
        let store = try MiaiModelStore(directory: dir)
        XCTAssertEqual(store.downloads.count, 3)
        return store
    }

    private func fixture(_ is3P: Bool) -> URL {
        let name = is3P ? "replay-sanma-20261009-164439.mjai.jsonl" : "replay-20260803-020304.mjai.jsonl"
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/" + name)
    }

    private func opening(_ sanma: Bool, seat: Int = 0) -> [[String: Any]] {
        let players = sanma ? 3 : 4
        var hands = Array(repeating: Array(repeating: "?", count: 13), count: players)
        hands[seat] = ["1m","9m","1p","2p","3p","4p","5p","6p","7p","8p","9p","N","W"]
        return [
            ["type": "start_game", "id": seat, "names": Array(repeating: "", count: players), "is3P": sanma,
             MJAIEventKey.matchLength: "south"],
            ["type": "start_kyoku", "oya": seat, "tehais": hands, "bakaze": "E", "dora_marker": "1s",
             "kyoku": 1, "honba": 0, "kyotaku": 0, "scores": Array(repeating: sanma ? 35000 : 25000, count: players)]
        ]
    }

    private let draw: [String: Any] = ["type": "tsumo", "actor": 0, "pai": "2s"]

    func testPreferences() throws {
        let suite = "naki.tests.miai.\(UUID().uuidString)"
        defer { removeIsolatedSuite(suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("original", forKey: "unrelated")
        let settings = SettingsStore(defaults: defaults)
        XCTAssertNil(settings.localModels.sanma)
        XCTAssertNil(settings.localModels.yonma)
        let old = Data(#"{"sanma":"3p","yonma":"4p-H","eastOnly":true}"#.utf8)
        defaults.set(old, forKey: "naki.ai.local-models.v1")
        let restored = LocalModelChoice.load(from: defaults)
        XCTAssertEqual(restored.sanma, "3p")
        XCTAssertEqual(restored.yonma, "4p-H")
        let store = try store()
        settings.localModels.use(try store.resolve(.fourPlayer))
        XCTAssertEqual(SettingsStore(defaults: defaults).localModels, settings.localModels)
        settings.localModels.use(try store.resolve(.threePlayer))
        let next = SettingsStore(defaults: defaults)
        XCTAssertEqual(next.localModels.modelID(is3P: true), "3p")
        XCTAssertEqual(next.localModels.modelID(is3P: false), "4p")
        let persisted = try XCTUnwrap(defaults.data(forKey: "naki.ai.local-models.v1"))
        XCTAssertNil((try JSONSerialization.jsonObject(with: persisted) as? [String: Any])?["eastOnly"])
        next.localModels.use(try store.resolve(.fourPlayerH))
        next.localModels.removed("4p")
        XCTAssertEqual(next.localModels.yonma, "4p-H")
        next.localModels.removed("3p")
        XCTAssertNil(next.localModels.sanma)
        XCTAssertEqual(next.localModels.yonma, "4p-H")
        next.localModels.use(try store.resolve(.threePlayer))
        next.localModels.removed("4p-H")
        XCTAssertNil(next.localModels.yonma)
        XCTAssertEqual(next.localModels.sanma, "3p")
        next.localModels.use(try store.resolve(.fourPlayer))
        next.localModels.useBundled(is3P: false)
        XCTAssertNil(next.localModels.yonma)
        XCTAssertEqual(next.localModels.sanma, "3p")
        XCTAssertEqual(SettingsStore(defaults: defaults).localModels, next.localModels)
        next.localModels.useBundled(is3P: true)
        XCTAssertNil(next.localModels.sanma)
        XCTAssertNil(defaults.object(forKey: "naki.ai.local-models.v1"))
        XCTAssertEqual(SettingsStore(defaults: defaults).localModels, LocalModelChoice())
        defaults.set(Data([255]), forKey: "naki.ai.local-models.v1")
        XCTAssertEqual(LocalModelChoice.load(from: defaults), LocalModelChoice())
        XCTAssertEqual(defaults.string(forKey: "unrelated"), "original")
    }

    func testSettingsKeepPickersVisibleWithoutGlobalRule() throws {
        let runtime = NakiRuntime()
        let previous = runtime.settings.localModels
        defer { runtime.settings.localModels = previous }
        let isolated = try XCTUnwrap(runtime.coordinator.bot.localModels?.store)
        let fixture = try store()
        func height(_ locale: String, width: CGFloat) throws -> Int {
            let content = LocalModelSettingsBox()
                .environment(\.naki, runtime.environment)
                .environment(\.locale, Locale(identifier: locale))
                .frame(width: width)
                .fixedSize(horizontal: false, vertical: true)
            let size = NSHostingView(rootView: content).fittingSize
            XCTAssertEqual(size.width, width, accuracy: 1)
            return Int(size.height.rounded())
        }
        for locale in ["zh-Hant", "zh-Hans", "en", "ja", "ko"] {
            for width: CGFloat in [330, 520] {
                runtime.settings.localModels = LocalModelChoice()
                let normal = try height(locale, width: width)
                // Both table pickers, the device picker, manager and review
                // entry remain visible before any optional model is installed.
                XCTAssertGreaterThan(normal, 230)
                runtime.settings.localModels.use(try fixture.resolve(.threePlayer))
                let sanma = try height(locale, width: width)
                XCTAssertEqual(sanma, normal, accuracy: 12)
                runtime.settings.localModels.useBundled(is3P: true)
                runtime.settings.localModels.use(try fixture.resolve(.fourPlayerH))
                let yonma = try height(locale, width: width)
                XCTAssertEqual(yonma, normal, accuracy: 12)
                runtime.settings.localModels.use(try fixture.resolve(.threePlayer))
                XCTAssertEqual(try height(locale, width: width), max(yonma, sanma), accuracy: 12)
                runtime.settings.localModels.useBundled(is3P: false)
                runtime.settings.localModels.removed("3p")
                XCTAssertEqual(try height(locale, width: width), normal)
            }
        }
        XCTAssertFalse(fs.fileExists(atPath: isolated.directory.path))
    }

    func testRuntimeWiring() throws {
        XCTAssertTrue(SettingsStore.isTestHost)
        let runtime = NakiRuntime()
        let wired = try XCTUnwrap(runtime.coordinator.bot.localModels)
        XCTAssertTrue(wired.store === LocalModelConfiguration.appStore)
        XCTAssertFalse(fs.fileExists(atPath: wired.store.directory.path))
        XCTAssertTrue(wired.store.directory.path.hasPrefix(fs.temporaryDirectory.path))
        let previous = runtime.settings.localModels
        defer { runtime.settings.localModels = previous }
        runtime.settings.localModels = LocalModelChoice()
        let choice = try store().resolve(.fourPlayerH)
        runtime.settings.localModels.use(choice)
        XCTAssertEqual(wired.current().yonma, "4p-H")
        let fixed = try XCTUnwrap(LocalModelConfiguration.replay(wired.current()))
        runtime.settings.localModels.useBundled(is3P: false)
        XCTAssertNil(wired.current().yonma)
        XCTAssertEqual(fixed.current().yonma, "4p-H")
        XCTAssertTrue(fixed.store === wired.store)
        XCTAssertFalse(fs.fileExists(atPath: wired.store.directory.path))
    }

    private func active(_ item: MiaiDownload, fallback: Bool = false) -> LocalAnalysisState {
        .active(LoadedModel(info: item.info, requested: .all, configured: fallback ? .cpuOnly : .all))
    }

    func testLiveSelectionAndAuthorization() async throws {
        let store = try store()
        for variant in MiaiVariant.allCases {
            let ops = LiqiOperationStore()
            let controller = NativeBotController(operations: ops)
            let sanma = variant == .threePlayer
            let selection = Selection()
            selection.value.use(try store.resolve(variant))
            controller.localModels = LocalModelConfiguration(store: store) { selection.value }
            try controller.createBot(playerId: 0, is3P: sanma)
            XCTAssertNil(controller.botState.loadedModel)
            let events = opening(sanma)
            _ = try await controller.react(event: events[0])
            XCTAssertEqual(controller.botState.localAnalysis, .waitingForRound)
            XCTAssertNil(controller.botState.actualTitle)
            XCTAssertEqual(controller.botState.matchLength, .south)
            _ = try await controller.react(event: events[1])
            XCTAssertEqual(controller.botState.localAnalysis, active(try store.resolve(variant)))
            let seq = ops.record(seat: 0, operations: [LiqiOperation(type: .discard)], source: "test").sequence
            var offered = draw
            offered[MJAIEventKey.oplistSequence] = seq
            selection.value.useBundled(is3P: sanma)
            let action = try await controller.react(event: offered, requireLiveAuthorization: true)
            XCTAssertNotNil(action)
            XCTAssertEqual(controller.botState.modelName, "Miai " + variant.rawValue)
            XCTAssertFalse(controller.lastRecommendations.isEmpty)
            XCTAssertEqual(controller.lastRecommendationsOplistSequence, seq)
            XCTAssertEqual(controller.lastDecisionSource, sanma ? "local-miai3p" : "local-miai4p")
            XCTAssertEqual(controller.botState.isSanmaCapableDecision, sanma)
            let decision = try XCTUnwrap(controller.lastInference)
            XCTAssertEqual(decision.name, try store.resolve(variant).info.displayName)
            XCTAssertEqual(decision.title, try store.resolve(variant).info.title)
            XCTAssertEqual(controller.botState.inference, decision)
            _ = try await controller.react(event: ["type":"end_kyoku"])
            XCTAssertTrue(controller.lastRecommendations.isEmpty)
            let between = controller.botState
            XCTAssertEqual(between.localAnalysis, .waitingForRound)
            XCTAssertEqual(between.modelName, "")
            XCTAssertNil(between.inference)
            XCTAssertNil(between.loadedModel)
            XCTAssertNil(between.actualTitle)
            XCTAssertEqual(Mirror(reflecting: between.modelDisplayKey).descendant("key") as? String, "等待下一局")
            XCTAssertEqual(between.matchLength, .south)
            _ = try await controller.react(event: opening(sanma)[1])
            XCTAssertEqual(controller.botState.localAnalysis, .bundled)
            _ = try await controller.react(event: offered, requireLiveAuthorization: true)
            XCTAssertEqual(controller.lastDecisionSource, sanma ? "local-akagi3p" : "local")
            XCTAssertEqual(controller.lastInference, .local(.builtin(is3P: sanma)))
            XCTAssertNotEqual(controller.lastInference, decision)
            selection.value.use(try store.resolve(variant))
            for seqValue in [seq + 1, nil] as [UInt64?] {
                _ = try await controller.react(event: ["type":"end_kyoku"])
                _ = try await controller.react(event: opening(sanma)[1])
                var event = draw
                event[MJAIEventKey.oplistSequence] = seqValue
                _ = try await controller.react(event: event, requireLiveAuthorization: true)
                XCTAssertNil(controller.lastRecommendationsOplistSequence)
                XCTAssertTrue(controller.lastRecommendations.isEmpty)
            }
            controller.deleteBot()
            XCTAssertEqual(controller.botState.localAnalysis, .bundled)
            XCTAssertFalse(controller.isInitialized)
        }
    }

    private func decision(_ events: [[String: Any]], legal: Int = 2, probability: Double = 0.7) throws -> MiaiDecision {
        let options = try events.enumerated().map { idx, event -> [String: Any] in
            let encoded = try JSONSerialization.data(withJSONObject: event)
            return ["id": idx, "probability": idx == 0 ? probability : 0.1,
                    "actionJSON": String(decoding: encoded, as: UTF8.self)]
        }
        let data = try JSONSerialization.data(withJSONObject: ["line": 3, "hand": 1, "legalCount": legal, "options": options])
        return try JSONDecoder().decode(MiaiDecision.self, from: data)
    }

    func testMapper() throws {
        let reach: [String: Any] = ["type":"reach_dahai", "actor":0, "pai":"5pr", "tsumogiri":false]
        let cut: [String: Any] = ["type":"dahai", "actor":0, "pai":"5pr"]
        let pass: [String: Any] = ["type":"none"]
        let kita: [String: Any] = ["type":"kita","actor":0,"pai":"N"]
        let chi: [String: Any] = ["type":"chi","actor":0,"pai":"4s","consumed":["5sr","6s"]]
        let response = try MiaiBot.reaction(decision([reach, cut, pass], legal: 3), last: draw, seat: 0, is3P: false)
        XCTAssertEqual(response.action?["type"] as? String, "reach")
        XCTAssertFalse(response.forced)
        XCTAssertEqual(response.source, "local-miai4p")
        XCTAssertEqual(response.recommendations.map(\.actionType), [.riichi, .discard, .none])
        guard response.recommendations.count == 3 else {
            return XCTFail("Expected separate riichi, discard and pass rows")
        }
        XCTAssertEqual(response.recommendations[1].tile?.mjaiString, "5pr")
        XCTAssertEqual(response.recommendations[0].probability, 0.7, accuracy: 0.00001)
        XCTAssertEqual(response.recommendations[1].probability, 0.7, accuracy: 0.00001)
        XCTAssertEqual(response.recommendations[2].probability, 0.1, accuracy: 0.00001)
        let extraction = try MiaiBot.reaction(decision([kita], legal: 1), last: draw, seat: 0, is3P: true)
        XCTAssertEqual(extraction.action?["type"] as? String, "nukidora")
        XCTAssertTrue(extraction.forced)
        XCTAssertEqual(extraction.source, "local-miai3p")
        XCTAssertEqual(extraction.recommendations.map(\.actionType), [.kita])
        let called = try MiaiBot.reaction(decision([chi]), last: draw, seat: 0, is3P: false)
        XCTAssertEqual(called.recommendations.first?.chiVariant, 0)
        XCTAssertEqual(called.recommendations.first?.consumed, ["5sr", "6s"])
        for kind in ["chi","pon"] {
            let last: [String: Any] = ["type":kind,"actor":0]
            let post = try MiaiBot.reaction(decision([cut]), last: last, seat: 0, is3P: false)
            XCTAssertNil(post.action)
            XCTAssertEqual(post.recommendations.first?.tile?.mjaiString, "5pr")
        }
        for event in [kita, ["type":"other","actor":0], ["type":"dahai","actor":1,"pai":"2s"],
                      ["type":"reach_dahai","actor":0], ["type":"dahai","actor":0,"pai":"?"]] as [[String: Any]] {
            XCTAssertThrowsError(try MiaiBot.reaction(decision([event]), last: draw, seat: 0, is3P: false))
        }
        XCTAssertThrowsError(try MiaiBot.reaction(decision([chi]), last: draw, seat: 0, is3P: true))
        XCTAssertThrowsError(try MiaiBot.reaction(decision([]), last: draw, seat: 0, is3P: true))
        XCTAssertThrowsError(try MiaiBot.reaction(decision([cut], probability: -1), last: draw, seat: 0, is3P: true))
    }

    func testReplayThroughNakiMatchesAllSDKDecisions() async throws {
        let store = try store()
        for variant in MiaiVariant.allCases {
            let url = fixture(variant.players == 3)
            let loaded = try store.open(variant, preferences: .init(hardware: .cpuOnly))
            let reference = try MiaiReplay.review(Data(contentsOf: url), model: loaded)
            let events = try GameRecorder.load(url)
            let viewer = try XCTUnwrap(events.first?["id"] as? Int)
            let choice = Selection()
            choice.value.use(loaded.descriptor)
            var steps = [Int: [Recommendation]]()
            let result = try await ReplaySupport.run(events: events, limit: 3, source: "local",
                models: LocalModelConfiguration(store: store) { choice.value }, length: .south) { index, status, rows in
                XCTAssertEqual(status.modelName, "Miai " + variant.rawValue, "line \(index + 1)")
                XCTAssertEqual(status.matchLength, .south)
                XCTAssertEqual(status.actualTitle, loaded.descriptor.info.title)
                XCTAssertEqual(status.inference?.name, loaded.descriptor.info.displayName)
                XCTAssertNil(status.cloudHost)
                XCTAssertEqual(status.decisionSource, variant == .threePlayer ? "local-miai3p" : "local-miai4p")
                steps[index + 1] = rows
            }
            let output = try XCTUnwrap(result as? [String: Any])
            let errors = try XCTUnwrap(output["errors"] as? [[String: Any]])
            XCTAssertEqual(errors.count, 0)
            XCTAssertEqual(output["truncated"] as? Bool, true)
            XCTAssertEqual(output["decisionCount"] as? Int, 3)
            XCTAssertEqual(steps.keys.sorted(), reference.decisions.map(\.line))
            for decision in reference.decisions {
                let rows = try XCTUnwrap(steps[decision.line])
                let expected = try MiaiBot.reaction(decision, last: events[decision.line - 1],
                                                    seat: viewer, is3P: variant.players == 3)
                XCTAssertEqual(rows.first?.id, expected.recommendations.first?.id, "line \(decision.line)")
                XCTAssertEqual(try XCTUnwrap(rows.first?.probability),
                               try XCTUnwrap(expected.recommendations.first?.probability), accuracy: 0.005)
            }
        }
    }

    func testDamagedAndPartialRoundRecovery() async throws {
        let seed = try store()
        let choice = Selection()
        let item = try seed.resolve(.threePlayer)
        choice.value.use(item)
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        let store = try MiaiModelStore(directory: root)
        let controller = NativeBotController(operations: LiqiOperationStore())
        controller.localModels = LocalModelConfiguration(store: store) { choice.value }
        try controller.createBot(playerId: 0, is3P: true)
        let start = opening(true)
        for event in start { _ = try await controller.react(event: event) }
        _ = try await controller.react(event: draw)
        XCTAssertEqual(controller.botState.localAnalysis, .unavailable("3p"))
        XCTAssertEqual(controller.lastDecisionSource, "local-akagi3p")
        XCTAssertFalse(fs.fileExists(atPath: root.path))
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        try fs.copyItem(at: seed.directory.appendingPathComponent(item.id), to: root.appendingPathComponent(item.id))
        let notice = root.appendingPathComponent(item.id + "/active/NOTICE.txt")
        let original = try Data(contentsOf: notice)
        try Data([1]).write(to: notice, options: .atomic)
        _ = try await controller.react(event: ["type":"end_kyoku"])
        _ = try await controller.react(event: start[1])
        XCTAssertEqual(controller.botState.localAnalysis, .unavailable("3p"))
        try original.write(to: notice, options: .atomic)
        _ = try await controller.react(event: ["type":"end_kyoku"])
        var snapshot = start[1]
        snapshot[MJAIEventKey.fromSnapshot] = true
        _ = try await controller.react(event: snapshot)
        XCTAssertEqual(controller.botState.localAnalysis, .snapshot("3p"))
        _ = try await controller.react(event: ["type":"end_kyoku"])
        _ = try await controller.react(event: start[1])
        XCTAssertEqual(controller.botState.localAnalysis, active(try seed.resolve(.threePlayer)))
        do {
            _ = try await controller.react(event: ["type":"tsumo","actor":3,"pai":"1s"])
            XCTFail("bad seat accepted")
        } catch { XCTAssertTrue(controller.lastRecommendations.isEmpty) }
        XCTAssertEqual(controller.botState.localAnalysis, .unavailable("3p"))
        _ = try await controller.react(event: draw)
        XCTAssertEqual(controller.lastDecisionSource, "local-akagi3p")
        controller.deleteBot()
        XCTAssertEqual(controller.botState.localAnalysis, .bundled)
    }

    func testReviewLoaderFailureCancelAndReuse() async throws {
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        let store = try store()
        let selection = Selection()
        selection.value.use(try store.resolve(.threePlayer))
        let config = LocalModelConfiguration(store: store) { selection.value }
        let events = opening(true) + [draw, ["type":"end_kyoku"], ["type":"end_game"]]
        let lines = try events.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        let valid = Data((lines.joined(separator: "\n") + "\n").utf8)
        XCTAssertEqual(try GameRecorder.decode(valid).count, events.count)
        for bad in ["", "bad", "[]", "{}", "{\"type\":5}"] {
            var invalid = lines
            invalid.insert(bad, at: 2)
            XCTAssertThrowsError(try GameRecorder.decode(Data(invalid.joined(separator: "\n").utf8)))
        }
        let panel = LocalReview()
        panel.start(url: root, models: config)
        await panel.waitUntilIdle()
        XCTAssertFalse(panel.running)
        XCTAssertTrue(panel.failed)
        XCTAssertFalse(panel.complete)
        try valid.write(to: root)
        let link = root.appendingPathExtension("link")
        defer { try? fs.removeItem(at: link) }
        try fs.createSymbolicLink(at: link, withDestinationURL: root)
        let pipe = root.appendingPathExtension("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        defer { try? fs.removeItem(at: pipe) }
        for invalid in [link, pipe, root.deletingLastPathComponent(), URL(string: "https://example.invalid/log")!] {
            panel.start(url: invalid, models: config)
            await panel.waitUntilIdle()
            XCTAssertTrue(panel.failed)
            XCTAssertTrue(panel.steps.isEmpty)
            XCTAssertEqual(try Data(contentsOf: root), valid)
        }
        let large = try FileHandle(forWritingTo: root)
        try large.truncate(atOffset: 32 * 1024 * 1024 + 1)
        try large.close()
        do {
            _ = try await LocalReview.read(root, viewer: nil)
            XCTFail("Read a replay larger than 32 MiB")
        } catch {
            XCTAssertEqual((error as NSError).code, CocoaError.fileReadTooLarge.rawValue)
        }
        panel.start(url: root, models: config)
        await panel.waitUntilIdle()
        XCTAssertTrue(panel.failed)
        // Reuse the exact same URL instance after an atomic save, even with stale URL metadata.
        XCTAssertEqual(try root.resourceValues(forKeys: [.fileSizeKey]).fileSize, 32 * 1024 * 1024 + 1)
        try valid.write(to: root, options: .atomic)
        let reopened = try await LocalReview.read(root, viewer: nil)
        XCTAssertEqual(reopened, valid)
        panel.start(url: fixture(true), models: config)
        panel.cancel()
        XCTAssertFalse(panel.running)
        panel.start(url: root, models: config)
        await panel.waitUntilIdle()
        XCTAssertFalse(panel.running)
        XCTAssertTrue(panel.complete)
        XCTAssertFalse(panel.failed)
        XCTAssertEqual(panel.steps.map(\.id), [3])
        XCTAssertEqual(panel.steps.first?.status.decisionSource, "local-miai3p")
        XCTAssertFalse(panel.steps.first?.rows.isEmpty ?? true)
        try Data(lines.dropLast().joined(separator: "\n").utf8).write(to: root)
        panel.start(url: root, models: config)
        await panel.waitUntilIdle()
        XCTAssertFalse(panel.running)
        XCTAssertTrue(panel.failed)
        XCTAssertTrue(panel.steps.isEmpty)
        XCTAssertFalse(panel.complete)
        let invalidSequence = opening(true) + [draw, ["type":"hora", "actor":0, "target":0],
            ["type":"dora", "dora_marker":"2s"], ["type":"end_kyoku"], ["type":"end_game"]]
        let payload = try invalidSequence.map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
        }.joined(separator: "\n")
        try Data(payload.utf8).write(to: root)
        panel.start(url: root, models: config)
        await panel.waitUntilIdle()
        XCTAssertFalse(panel.running)
        XCTAssertTrue(panel.failed)
        XCTAssertTrue(panel.steps.isEmpty)
    }

    private final class Standby: MahjongBot {
        let identity = BotIdentity(name: "test", displayName: "Test", supports3P: true, isLocal: true)
        var holdsNext = false
        var failNext = false
        var waiting: CheckedContinuation<Void, Never>?
        var resets = 0
        var consumed = [String]()

        func reset() { resets += 1 }

        func react(events: [[String: Any]]) async throws -> BotReaction? {
            consumed.append(contentsOf: events.compactMap { $0["type"] as? String })
            if holdsNext {
                holdsNext = false
                await withCheckedContinuation { waiting = $0 }
            }
            if failNext {
                failNext = false
                throw MiaiError.invalidFrame
            }
            return BotReaction(action: ["type":"none"], recommendations: [], source: "test")
        }
    }

    func testPendingWorkResetAndCancellation() async throws {
        let seed = try store()
        let choices = Selection()
        choices.value.use(try seed.resolve(.threePlayer))
        let config = LocalModelConfiguration(store: seed) { choices.value }
        let backup = Standby()
        let bot = MiaiBot(bundled: backup, config: config, seat: 0, is3P: true)
        let start = opening(true)
        XCTAssertEqual(bot.identity, backup.identity)
        let empty = try await bot.react(events: [])
        XCTAssertNil(empty)
        XCTAssertTrue(backup.consumed.isEmpty)
        for boundary in ["end_kyoku","end_game","start_game","reset","cancel","event"] {
            backup.holdsNext = true
            let first = Task { try await bot.react(events: start) }
            for _ in 0..<1024 where backup.waiting == nil { await Task.yield() }
            XCTAssertNotNil(backup.waiting)
            XCTAssertEqual(bot.state, .waitingForRound, "等待模型開啟時不可先顯示內建引擎")
            switch boundary {
            case "reset": bot.reset()
            case "cancel": first.cancel()
            case "event":
                let decision = try await bot.react(events: [draw])
                XCTAssertEqual(decision?.source, "local-miai3p")
                XCTAssertFalse(decision?.recommendations.isEmpty ?? true)
            default:
                _ = try await bot.react(events: [["type": boundary]])
            }
            let pending = try XCTUnwrap(backup.waiting)
            backup.waiting = nil
            pending.resume()
            do {
                let result = try await first.value
                XCTAssertNil(result, boundary)
                XCTAssertNotEqual(boundary, "cancel")
            } catch {
                XCTAssertEqual(boundary, "cancel")
                XCTAssertTrue(error is CancellationError)
            }
            // A closed round must also release its projector and KV storage.
            XCTAssertEqual(bot.length, ["start_game", "end_game", "reset"].contains(boundary) ? nil : .south, boundary)
            let round = Mirror(reflecting: bot).descendant("round", "some")
            XCTAssertEqual(round != nil, boundary == "event", boundary)
            XCTAssertNil(Mirror(reflecting: bot).descendant("pending", "some"))
            switch boundary {
            case "event":
                XCTAssertEqual(bot.state, active(try seed.resolve(.threePlayer)))
                XCTAssertEqual(bot.identity.name, "miai-3p")
                XCTAssertEqual(bot.identity.displayName, "Miai 3p")
                XCTAssertTrue(bot.identity.supports3P)
                XCTAssertTrue(bot.identity.isLocal)
            case "cancel": XCTAssertEqual(bot.state, .unavailable("3p"))
            default: XCTAssertEqual(bot.state, .waitingForRound, boundary)
            }
        }
        XCTAssertEqual(backup.resets, 1)
        bot.reset()
        XCTAssertEqual(backup.resets, 2)
        // Cancellation must also work while using only the bundled standby.
        backup.holdsNext = true
        let cancelled = Task { try await bot.react(events: [draw]) }
        for _ in 0..<1024 where backup.waiting == nil { await Task.yield() }
        let pending = try XCTUnwrap(backup.waiting)
        backup.waiting = nil
        cancelled.cancel()
        pending.resume()
        do {
            _ = try await cancelled.value
            XCTFail("Delivered a standby decision after cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        let output = try await bot.react(events: [draw])
        XCTAssertEqual(output?.source, "test")
        XCTAssertEqual(bot.state, .waitingForRound)
        XCTAssertEqual(bot.identity, backup.identity)
    }

    func testYonmaIndependentLoadAndStatusLabels() async throws {
        let seed = try store()
        let choices = Selection()
        let config = LocalModelConfiguration(store: seed) { choices.value }
        let controller = NativeBotController(operations: LiqiOperationStore())
        controller.makeYonmaLocal = { _ in throw MiaiError.notInstalled }
        controller.localModels = config
        XCTAssertThrowsError(try controller.createBot(playerId: 0))
        XCTAssertFalse(controller.isInitialized)
        choices.value.use(try seed.resolve(.fourPlayerH))
        try controller.createBot(playerId: 0)
        for e in opening(false) + [draw] { _ = try await controller.react(event: e) }
        XCTAssertEqual(controller.botState.localAnalysis, active(try seed.resolve(.fourPlayerH)))
        XCTAssertEqual(controller.lastDecisionSource, "local-miai4p")
        XCTAssertFalse(controller.lastRecommendations.isEmpty)
        controller.deleteBot()

        func display(_ status: BotStatus) -> String {
            Mirror(reflecting: status.modelDisplayKey).descendant("key") as? String ?? ""
        }
        for three in [true, false] {
            var status = BotStatus()
            status.is3P = three
            status.modelName = "Miai"
            let id = three ? "3p" : "4p-H"
            status.decisionSource = three ? "local-miai3p" : "local-miai4p"
            let item = try seed.resolve(three ? .threePlayer : .fourPlayerH)
            status.localAnalysis = active(item)
            XCTAssertNil(status.actualTitle)
            status.isActive = true
            XCTAssertEqual(status.actualTitle, item.info.title)
            XCTAssertEqual(display(status), "%@")
            status.localAnalysis = active(item, fallback: true)
            XCTAssertEqual(display(status), "%@ · CPU")
            status.decisionSource = "cloud:example"
            XCTAssertEqual(display(status), three ? "雲端推論 (3P)" : "雲端推論 (4P)")
            status.localAnalysis = .unavailable(id)
            status.modelName = BotStatus.cloudOnlyModelName
            XCTAssertEqual(display(status), three ? "雲端推論 (3P)" : "雲端推論 (4P)")
            status.decisionSource = "local"
            XCTAssertEqual(display(status), three ? "雲端推論 (3P) ⚠️ 未生效，無推論" : "本機引擎無法使用")
        }
    }

    func testRecorderRejectsUnencodableEventWithoutPublishingPartialFile() throws {
        let folder = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: folder) }
        let recorder = GameRecorder(directory: folder)
        recorder.startGame()
        for event in opening(true) { recorder.record(event) }
        recorder.record(["type":"tsumo", "actor":0, "pai":Date()])
        recorder.record(["type":"end_game"])
        XCTAssertNil(recorder.finishGame())
        XCTAssertNil(recorder.finishGame())
        XCTAssertTrue(GameRecorder.recordedGames(in: folder).isEmpty)
        recorder.startGame()
        let events = opening(true) + [draw, ["type":"end_kyoku"], ["type":"end_game"]]
        for event in events { recorder.record(event) }
        let url = try XCTUnwrap(recorder.finishGame())
        let saved = try GameRecorder.load(url)
        XCTAssertEqual(saved.count, events.count)
        XCTAssertEqual(saved.first?["names"] as? [String], ["Player0","Player1","Player2"])
        XCTAssertEqual(GameRecorder.recordedGames(in: folder), [url.lastPathComponent])
    }

    func testIndependentEnginesAndRecovery() async throws {
        let seed = try store()
        let choices = Selection()
        choices.value.use(try seed.resolve(.threePlayer))
        let config = LocalModelConfiguration(store: seed) { choices.value }
        let operations = LiqiOperationStore()
        let controller = NativeBotController(operations: operations)
        try controller.createBot(playerId: 0, is3P: false)
        XCTAssertEqual(controller.botState.modelName, "mortal")
        controller.deleteBot()
        controller.makeSanmaLocal = { _ in throw MiaiError.notInstalled }
        // Even with neither engine, lifecycle events still have a consumer.
        try controller.createBot(playerId: 0, is3P: true)
        XCTAssertTrue(controller.isInitialized)
        XCTAssertEqual(controller.botState.modelName, "cloud-only")
        controller.deleteBot()
        var requests = 0
        controller.cloudConfigProvider = { requests += 1; return nil }
        controller.localModels = config
        try controller.createBot(playerId: 0, is3P: true)
        let start = opening(true)
        for e in start { _ = try await controller.react(event: e) }
        var offered = draw
        offered[MJAIEventKey.oplistSequence] = operations.record(
            seat: 0, operations: [LiqiOperation(type: .discard)], source: "test").sequence
        _ = try await controller.react(event: offered, requireLiveAuthorization: true)
        XCTAssertEqual(requests, 1)
        operations.clear()
        XCTAssertEqual(controller.botState.localAnalysis, active(try seed.resolve(.threePlayer)))
        XCTAssertEqual(controller.lastDecisionSource, "local-miai3p")
        XCTAssertFalse(controller.lastRecommendations.isEmpty)
        for bad: Any in [1, false, "0"] {
            do {
                _ = try await controller.react(event: ["type":"start_game", "id":bad])
                XCTFail("Accepted an invalid viewer")
            } catch { XCTAssertTrue(error is NativeBotError) }
            XCTAssertEqual(controller.botState.localAnalysis, .unavailable("3p"))
            XCTAssertTrue(controller.lastRecommendations.isEmpty)
            XCTAssertFalse(controller.botState.isSanmaCapableDecision)
            XCTAssertEqual(controller.botState.modelName, "cloud-only")
        }
        choices.value.useBundled(is3P: true)
        _ = try await controller.react(event: start[1])
        _ = try await controller.react(event: draw)
        XCTAssertTrue(controller.lastRecommendations.isEmpty)
        XCTAssertEqual(controller.botState.localAnalysis, .bundled)
        XCTAssertNil(controller.botState.cloudHost)
        controller.deleteBot()
        choices.value.use(try seed.resolve(.threePlayer))
        let solo = MiaiBot(bundled: nil, config: config, seat: 0, is3P: true)
        XCTAssertFalse(solo.hasLocalEngine)
        let proxy = CloudBot(local: solo, playerId: 0, is3P: true, configProvider: { nil },
                             serverAuthorization: { _ in false }, canDecline: { false })
        XCTAssertEqual(proxy.identity.name, "cloud-only")
        XCTAssertFalse(proxy.identity.isLocal)
        _ = try await solo.react(events: start + [draw])
        XCTAssertTrue(solo.hasLocalEngine)
        XCTAssertEqual(proxy.identity.name, "miai-3p")
        XCTAssertTrue(proxy.identity.isLocal)
        solo.invalidateRound()
        XCTAssertFalse(solo.hasLocalEngine)
        let backup = Standby()
        let bot = MiaiBot(bundled: backup, config: config, seat: 0, is3P: true)
        XCTAssertTrue(bot.hasLocalEngine)
        backup.failNext = true
        let fresh = try await bot.react(events: start + [draw])
        XCTAssertEqual(fresh?.source, "local-miai3p")
        let invalid = try await bot.react(events: [["type":"tsumo", "actor":9, "pai":"?"]])
        XCTAssertNil(invalid)
        XCTAssertEqual(bot.state, .unavailable("3p"))
        let dropped = try await bot.react(events: [draw])
        XCTAssertNil(dropped)
        for key in [MJAIEventKey.fromSnapshot, MJAIEventKey.snapshotState, MJAIEventKey.snapshotConsumed] {
            var snapshot = start[1]
            snapshot[key] = true
            let fallback = try await bot.react(events: [snapshot])
            XCTAssertEqual(bot.state, .snapshot("3p"))
            XCTAssertEqual(fallback?.source, "test")
            XCTAssertEqual(bot.identity.name, "test")
        }
        _ = try await bot.react(events: start)
        let nonJSON = try await bot.react(events: [["type":"dora", "invalid":Date()]])
        XCTAssertEqual(nonJSON?.source, "test")
        XCTAssertEqual(bot.state, .unavailable("3p"))
        choices.value = try JSONDecoder().decode(LocalModelChoice.self,
            from: Data(#"{"sanma":"4p","eastOnly":false}"#.utf8))
        let mismatch = try await bot.react(events: start + [draw])
        XCTAssertEqual(mismatch?.source, "test")
        XCTAssertEqual(bot.state, .unavailable("4p"))
    }

    func testExplicitReplaySeatAndSources() async throws {
        let seed = try store()
        let choices = Selection()
        choices.value.use(try seed.resolve(.threePlayer))
        let config = LocalModelConfiguration(store: seed) { choices.value }
        let url = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: url) }
        for value: Any in [true, -1, 4, 0.5, "0"] { XCTAssertThrowsError(try ReplaySupport.seat(value)) }
        XCTAssertNil(try ReplaySupport.seat(nil))
        for id in 0...3 { XCTAssertEqual(try ReplaySupport.seat(id), id) }
        var input = opening(true) + [draw, ["type":"end_kyoku"], ["type":"end_game"]]
        input[0].removeValue(forKey: "id")
        input[2][MJAIEventKey.oplistSequence] = UInt64(90)
        let header = ReplaySupport.offlineEvent(input[0], playerId: 2)
        XCTAssertEqual(header["id"] as? Int, 2)
        XCTAssertNil(input[0]["id"])
        var ordinary = input[2]
        ordinary["id"] = 91
        let offline = ReplaySupport.offlineEvent(ordinary, playerId: 2)
        XCTAssertEqual(offline["id"] as? Int, 91)
        XCTAssertNil(offline[MJAIEventKey.oplistSequence])
        XCTAssertEqual(ordinary[MJAIEventKey.oplistSequence] as? UInt64, 90)
        XCTAssertNil(ReplaySupport.offlineEvent(input[2], playerId: 2)["id"])
        for three in [true, false] {
            var legacy = opening(three) + [draw, ["type":"end_kyoku"], ["type":"end_game"]]
            legacy[0].removeValue(forKey: "is3P")
            let report = try await ReplaySupport.run(events: legacy, limit: 1, source: "legacy", models: config)
            let fields = try XCTUnwrap(report as? [String: Any])
            XCTAssertEqual(fields["is3P"] as? Bool, three)
            XCTAssertEqual(fields["playerId"] as? Int, 0)
            XCTAssertEqual((fields["errors"] as? [[String: Any]])?.count, 0)
        }
        let data = try input.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try Data(data.joined(separator: "\n").utf8).write(to: url)
        let panel = LocalReview()
        for viewer in [nil, 0, 3, -1] as [Int?] {
            panel.start(url: url, models: config, viewer: viewer)
            await panel.waitUntilIdle()
            XCTAssertEqual(panel.complete, viewer == 0)
            XCTAssertEqual(panel.failed, viewer != 0)
            XCTAssertEqual(panel.steps.map(\.id), viewer == 0 ? [3] : [])
            XCTAssertFalse(panel.running)
            if viewer == 0 {
                XCTAssertEqual(panel.steps.first?.status.modelName, "Miai 3p")
                XCTAssertEqual(panel.steps.first?.status.decisionSource, "local-miai3p")
            }
        }
        input[0]["id"] = 0
        for kind in ["conflict", "duplicate", "mode", "boolean", "out-of-range", "missing"] {
            var events = input
            switch kind {
            case "duplicate": events.insert(input[0], at: 2)
            case "mode": events[0]["is3P"] = 1
            case "boolean": events[0]["id"] = false
            case "out-of-range": events[0]["id"] = 3
            case "missing": events.removeFirst()
            default: break
            }
            do {
                _ = try await ReplaySupport.run(events: events, limit: 4, source: "fixture", models: config,
                                                viewer: kind == "conflict" ? 1 : nil)
                XCTFail("accepted " + kind)
            } catch { XCTAssertFalse(error is CancellationError) }
        }
        var status = BotStatus()
        for name in ["local-miai3p-old", "local-miai4p", "local", "miai", ""] {
            status.decisionSource = name
            XCTAssertFalse(status.isSanmaCapableDecision)
        }
        status.decisionSource = "local-miai3p"
        XCTAssertTrue(status.isSanmaCapableDecision)
        status.decisionSource = "local-akagi3p"
        XCTAssertTrue(status.isSanmaCapableDecision)
    }
}
// MARK: - Rules belong to the authenticated game, not to the current wind or to a preference.
extension MiaiIntegrationTests {
    func testAuthenticatedGameModesAndMalformedConfig() throws {
        // GameConfig.mode.mode and GameConfig.meta.mode_id use different tables.
        func raw(_ input: [LiqiField]) -> [ProtobufBlock] {
            decodeProtobufBlocks(Data(LiqiEncoder.encodeFields(input)), keepFixed: true) { _ in XCTFail("wire") }
        }
        func decode(_ config: [LiqiField]) throws -> AuthGameRules {
            try AuthGameRules.decode(raw([.message(field: 5, fields: config)]))
        }
        func direct(_ mode: Int) -> LiqiField {
            .message(field: 2, fields: [.int(field: 1, value: mode)])
        }
        func ranked(_ id: Int) -> LiqiField {
            .message(field: 3, fields: [.int(field: 2, value: id)])
        }
        let groups: [(Bool, Int, MatchLength, [Int])] = [
            (false, 1, .east, [2,5,8,11,15]), (false, 2, .south, [3,6,9,12,16]),
            (true, 11, .east, [17,19,21,23,25]), (true, 12, .south, [18,20,22,24,26])
        ]
        XCTAssertEqual(Set(MatchModeTable.entries.map(\.id)), Set(groups.flatMap { $0.3 }))
        for (three, mode, length, ids) in groups {
            let friend = try decode([direct(mode)])
            XCTAssertEqual(friend.mode, mode)
            XCTAssertNil(friend.modeID)
            XCTAssertEqual(friend.length(is3P: three), length)
            XCTAssertNil(friend.length(is3P: !three))
            for id in ids {
                let rule = try decode([ranked(id)])
                XCTAssertNil(rule.mode)
                XCTAssertEqual(rule.modeID, id)
                XCTAssertEqual(rule.length(is3P: three), length)
                XCTAssertNil(rule.length(is3P: !three))
                XCTAssertEqual(try decode([direct(mode), ranked(id)]).length(is3P: three), length)
                XCTAssertNil(try decode([direct(mode % 2 == 1 ? mode + 1 : mode - 1), ranked(id)]).length(is3P: three))
            }
        }
        XCTAssertNil(try decode([]).length(is3P: false))
        XCTAssertNil(try decode([ranked(1000)]).length(is3P: false))
        XCTAssertNil(try decode([direct(0)]).length(is3P: false))
        XCTAssertNil(try decode([direct(12), ranked(2)]).length(is3P: true))
        XCTAssertEqual(try decode([direct(2), ranked(0)]).length(is3P: false), .south)
        XCTAssertThrowsError(try decode([direct(1), direct(1)]))
        XCTAssertThrowsError(try decode([ranked(2), ranked(3)]))
        XCTAssertThrowsError(try decode([.int(field: 2, value: 1)]))
        XCTAssertThrowsError(try decode([.bytes(field: 2, value: [8, 0x80])]))
        XCTAssertThrowsError(try decode([.message(field: 2, fields: [.string(field: 1, value: "1")])]))
        XCTAssertThrowsError(try decode([.message(field: 2, fields: [
            .varint(field: 1, value: UInt64(UInt32.max) + 1)])]))
        XCTAssertThrowsError(try AuthGameRules.decode(raw([.int(field: 5, value: 1)])))
    }

    func testBridgeRuleResetsAndReconnect() throws {
        let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: LiqiOperationStore())
        let id = 4242
        func response(_ msg: UInt16, _ fields: [LiqiField]) -> Data {
            Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: msg, method: "",
                                            payload: LiqiEncoder.encodeFields(fields)))
        }
        func login() {
            _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: ".lq.Lobby.oauth2Login",
                                                                      fields: [], msgId: 1)))
            _ = bridge.parse(response(1, [.int(field: 2, value: id)]))
        }
        func opening(_ key: String, mode: Int? = nil, ranked: Int? = nil,
                     bad: Bool = false, three: Bool = false) throws -> [String: Any] {
            _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: ".lq.FastTest.authGame",
                fields: [.int(field: 1, value: id), .string(field: 3, value: key)], msgId: 42)))
            let seats = three ? [id,2,3] : [id,2,3,4]
            var fields: [LiqiField] = [.bytes(field: 3, value: seats.flatMap { LiqiEncoder.encodeVarint(UInt64($0)) })]
            var config = [LiqiField]()
            if let mode { config.append(.message(field: 2, fields: [.int(field: 1, value: mode)])) }
            if let ranked { config.append(.message(field: 3, fields: [.int(field: 2, value: ranked)])) }
            if bad { config.append(.bytes(field: 2, value: [8,0x80])) }
            if !config.isEmpty { fields.append(.message(field: 5, fields: config)) }
            let event = try XCTUnwrap(bridge.parse(response(42, fields))?.first)
            XCTAssertEqual(event["type"] as? String, "start_game")
            XCTAssertNil(event["gameUuid"])
            XCTAssertNil(event["gameMode"])
            XCTAssertNil(event["rankedModeID"])
            return event
        }
        login()
        XCTAssertEqual(MatchLength.read(try opening("a", mode: 2)), .south)
        bridge.reset()
        let reconnect = try opening("a")
        XCTAssertEqual(reconnect[MJAIEventKey.resumesGame] as? Bool, true)
        XCTAssertEqual(MatchLength.read(reconnect), .south)
        XCTAssertNil(MatchLength.read(try opening("b")))
        XCTAssertEqual(MatchLength.read(try opening("b", ranked: 2)), .east)
        let damaged = try opening("b", bad: true)
        XCTAssertNil(MatchLength.read(damaged))
        XCTAssertEqual(damaged[MJAIEventKey.invalidLength] as? Bool, true)
        XCTAssertNil(MatchLength.read(try opening("b")))
        XCTAssertEqual(MatchLength.read(try opening("b", mode: 1)), .east)
        XCTAssertNil(MatchLength.read(try opening("b", three: true)))
        XCTAssertEqual(MatchLength.read(try opening("b", mode: 12, three: true)), .south)
        let conflict = try opening("b", mode: 11, ranked: 18, three: true)
        XCTAssertEqual(conflict[MJAIEventKey.invalidLength] as? Bool, true)
        XCTAssertNil(MatchLength.read(conflict))
        XCTAssertEqual(MatchLength.read(try opening("c", ranked: 21, three: true)), .east)
        bridge.fullReset()
        login()
        XCTAssertNil(MatchLength.read(try opening("c", three: true)))
        XCTAssertEqual(MatchLength.read(try opening("", mode: 1)), .east)
        XCTAssertNil(MatchLength.read(try opening("")))
        XCTAssertEqual(MatchLength.read(try opening(" \n ", mode: 2)), .south)
        let blank = try opening(" \n ")
        XCTAssertNil(blank[MJAIEventKey.resumesGame])
        XCTAssertNil(MatchLength.read(blank))
    }
}
extension MiaiIntegrationTests {
    func testMatchScopeAndRecording() throws {
        let folder = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: folder) }
        let recorder = GameRecorder(directory: folder)
        let stream = MJAIEventStream(recorder: recorder)
        let key = MJAIEventKey.matchLength
        let temporary = MJAIEventKey.temporaryLength
        var events = opening(false)
        events[0][key] = nil
        events[0][MJAIEventKey.invalidLength] = true
        events[0][MJAIEventKey.resumesGame] = true
        events[0][MJAIEventKey.oplistSequence] = UInt64(9)
        XCTAssertNil(stream.matchScope)
        recorder.updateOpening(length: .east, temporary: true)
        recorder.startGame()
        recorder.record(["type": "end_game"])
        XCTAssertNil(recorder.finishGame())
        stream.startNewGame()
        let first = try XCTUnwrap(stream.matchScope)
        XCTAssertFalse(stream.setMatchLength(.east, for: first, temporary: true))
        stream.emit(events[0])
        stream.emit(events[1])
        XCTAssertNil(stream.matchLength, "場風為東不代表賽制為東風")
        XCTAssertFalse(stream.setMatchLength(nil, for: first, temporary: true))
        XCTAssertFalse(stream.setMatchLength(.south, for: UUID(), temporary: true))
        XCTAssertTrue(stream.setMatchLength(.south, for: first, temporary: true))
        XCTAssertFalse(stream.setMatchLength(.east, for: first, temporary: true))
        XCTAssertEqual(stream.matchLength, .south)
        stream.stopConsumer()
        stream.expectRestoredRound()
        stream.emit(events[1])
        XCTAssertEqual(stream.matchLength, .south)
        stream.endGame()
        XCTAssertNil(stream.matchLength)
        XCTAssertNil(stream.matchScope)
        XCTAssertTrue(GameRecorder.recordedGames(in: folder).isEmpty, "導覽中斷不能留下缺少終局的錄影")
        XCTAssertFalse(stream.setMatchLength(.east, for: first, temporary: false))

        for (value, recorded, manual) in [(MatchLength.east, "east", true), (.south, "south", false),
                                          (.east, "east", false), (.east, "", false)] {
            stream.startNewGame()
            let next = try XCTUnwrap(stream.matchScope)
            XCTAssertNotEqual(next, first)
            events.forEach { stream.emit($0) }
            XCTAssertFalse(stream.setMatchLength(.south, for: first, temporary: true))
            XCTAssertNil(stream.matchLength)
            XCTAssertTrue(stream.setMatchLength(.east, for: next, temporary: true))
            if !manual {
                XCTAssertEqual(stream.setMatchLength(value, for: next, temporary: false), value != .east)
                if recorded.isEmpty { XCTAssertTrue(stream.setMatchLength(nil, for: next, temporary: false)) }
            }
            stream.emit(["type": "end_kyoku"])
            stream.emit(["type": "end_game"])
            let output = try GameRecorder.load(XCTUnwrap(recorder.finishGame()))
            let header = try XCTUnwrap(output.first)
            XCTAssertEqual(header[key] as? String, recorded.isEmpty ? nil : recorded)
            XCTAssertEqual(header[temporary] as? Bool, manual ? true : nil)
            XCTAssertNil(header[MJAIEventKey.invalidLength])
            XCTAssertNil(header[MJAIEventKey.resumesGame])
            XCTAssertNil(header[MJAIEventKey.oplistSequence])
            XCTAssertNil(output[1][key])
            XCTAssertNil(KyokuStreamAccumulator.apiEvent(header, is3P: false)[key])
            XCTAssertNil(KyokuStreamAccumulator.apiEvent(header, is3P: false)[temporary])
            stream.endGame()
        }
        XCTAssertEqual(GameRecorder.recordedGames(in: folder).count, 4)
    }

    // The coordinator publishes one response after each event, including
    // errors. Count completed snapshots independently of the state under test.
    @MainActor private final class OpeningResponses: BotResponseObserving {
        private(set) var count = 0
        private(set) var completed = XCTestExpectation(description: "Opening processed")
        nonisolated deinit {}
        func botDidRespond() {
            count += 1
            if count == 2 { completed.fulfill() }
        }
        func botDidReset() {
            count = 0
            completed = XCTestExpectation(description: "Opening processed")
        }
        func sessionDidChange() {}
        func roundDidBegin() {}
        func roundDidEnd() {}
        func gameDidEnd() {}
    }

    func testTemporaryLengthBelongsOnlyToLiveGame() async throws {
        let game = GameStore()
        let host = NakiWebCoordinator(store: game)
        let responses = OpeningResponses()
        host.observer = responses
        let seed = try store()
        let selection = Selection()
        selection.value.use(try seed.resolve(.fourPlayerH))
        host.bot.localModels = LocalModelConfiguration(store: seed) { selection.value }
        defer { host.eventStream.stopConsumer(); host.deleteBot() }
        let send = try XCTUnwrap(host.websocketHandler.onMJAIEvent)
        let intake = try XCTUnwrap(host.intake)
        // Distinguish an incorrect rule or game identity from slow model loading.
        // The FIFO transition runs after the coordinator has handled the opening.
        func accept(_ event: [String: Any]) async {
            send(event)
            await withCheckedContinuation { done in
                intake.afterPendingEvents { done.resume() }
            }
        }
        func finishOpening(file: StaticString = #filePath, line: UInt = #line) async {
            // The intake barrier schedules a separate consumer. Each new bot
            // must finish both start_game and start_kyoku before we read it.
            let result = await XCTWaiter.fulfillment(of: [responses.completed], timeout: 20)
            XCTAssertEqual(result, .completed, "Timed out waiting for bot responses", file: file, line: line)
            XCTAssertEqual(responses.count, 2, file: file, line: line)
        }
        var header = opening(false)[0]
        header[MJAIEventKey.matchLength] = nil
        let round = opening(false)[1]
        await accept(header)
        await accept(round)
        await finishOpening()
        XCTAssertEqual(game.botStatus.localAnalysis, .needsLength("4p-H"))
        let scope = try XCTUnwrap(game.matchScope)
        guard host.eventStream.matchScope == scope else {
            return XCTFail("The UI did not receive the active game identity")
        }
        XCTAssertNil(game.botStatus.matchLength)
        let previous = host.bot.generation
        game.isConnected = false
        await host.specifyLength(.east, for: scope)
        game.isConnected = true
        await host.specifyLength(.east, for: UUID())
        XCTAssertNil(host.eventStream.matchLength)
        XCTAssertEqual(host.bot.generation, previous)
        await host.specifyLength(.south, for: scope)
        guard host.eventStream.matchLength == .south, host.bot.generation != previous else {
            return XCTFail("The temporary rule should immediately restart the current model")
        }
        await finishOpening()
        XCTAssertEqual(game.botStatus.localAnalysis.downloaded?.info.modelID, "4p-H")
        XCTAssertEqual(game.botStatus.matchLength, .south)
        XCTAssertEqual(game.botStatus.loadedModel?.info.modelID, "4p-H")
        let after = host.bot.generation
        await host.specifyLength(.east, for: scope)
        XCTAssertEqual(host.bot.generation, after)
        XCTAssertEqual(host.eventStream.matchLength, .south)

        var resumed = header
        resumed[MJAIEventKey.resumesGame] = true
        await accept(resumed)
        guard game.matchScope == scope, host.eventStream.matchLength == .south,
              host.bot.generation != after else {
            return XCTFail("Reconnecting without rules must preserve the choice and rebuild the model")
        }
        await finishOpening()
        XCTAssertEqual(game.botStatus.matchLength, .south)
        resumed[MJAIEventKey.matchLength] = "east"
        await accept(resumed)
        guard host.eventStream.matchLength == .east else {
            return XCTFail("The authoritative rule must replace the temporary choice")
        }
        await finishOpening()
        XCTAssertEqual(game.botStatus.matchLength, .east)
        XCTAssertEqual(game.matchScope, scope)
        resumed[MJAIEventKey.matchLength] = nil
        resumed[MJAIEventKey.invalidLength] = true
        await accept(resumed)
        guard host.eventStream.matchLength == nil else {
            return XCTFail("Conflicting game rules must clear the previous match length")
        }
        await finishOpening()
        XCTAssertEqual(game.botStatus.localAnalysis, .needsLength("4p-H"))
        await accept(header)
        XCTAssertNotEqual(try XCTUnwrap(game.matchScope), scope)
        await host.specifyLength(.south, for: scope)
        XCTAssertNil(host.eventStream.matchLength)
        await accept(["type": "end_game"])
        XCTAssertFalse(host.bot.isInitialized)
        XCTAssertFalse(host.eventStream.isGameInProgress)
        XCTAssertNil(game.matchScope)
        XCTAssertNil(game.botStatus.loadedModel)
        XCTAssertNil(game.botStatus.actualTitle)
        await accept(header)
        XCTAssertTrue(host.bot.isInitialized)
        XCTAssertNotNil(game.matchScope)
        host.webNavigationDidStart()
        XCTAssertNil(game.matchScope)
        XCTAssertNil(host.eventStream.matchScope)
        XCTAssertFalse(game.isConnected)
    }
}
extension MiaiIntegrationTests {
    func testLibrarySelectionSeparationAndCancellation() async throws {
        let suite = "naki.tests.miai.\(UUID().uuidString)"
        defer { removeIsolatedSuite(suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let seed = try store()
        let library = MiaiLibrary(store: seed)
        let controller = LocalModelSelection()
        let four = try seed.resolve(.fourPlayer)
        let alt = try seed.resolve(.fourPlayerH)
        let three = try seed.resolve(.threePlayer)
        await library.waitUntilIdle()
        XCTAssertFalse(library.inspecting)
        XCTAssertEqual(library.installedCount, 3)
        XCTAssertEqual(Set(library.installed(players: 4).map(\.modelID)), ["4p", "4p-H"])
        XCTAssertEqual(library.installed(players: 3).map(\.modelID), ["3p"])
        XCTAssertEqual(settings.localModels, LocalModelChoice())
        func choose(_ item: ModelMenuItem, three: Bool = false) {
            controller.select(item, is3P: three, library: library, settings: settings)
        }
        for entry in [three.modelID, "not-installed"] {
            choose(.installed(entry))
            XCTAssertTrue(controller.failed)
            XCTAssertNil(controller.verifying)
            XCTAssertNil(settings.localModels.yonma)
        }
        choose(.manage)
        XCTAssertFalse(controller.failed)
        XCTAssertNil(controller.verifying)
        choose(.installed(three.modelID), three: true)
        XCTAssertEqual(controller.verifying, three.modelID)
        XCTAssertNil(settings.localModels.sanma)
        await controller.waitUntilIdle()
        XCTAssertEqual(settings.localModels.sanma, three.modelID)
        XCTAssertNil(controller.verifying, "驗證成功後必須解除選單鎖定")
        XCTAssertFalse(controller.failed)
        choose(.installed(alt.modelID))
        controller.cancel()
        await Task.yield()
        XCTAssertNil(controller.verifying)
        XCTAssertNil(settings.localModels.yonma)
        XCTAssertFalse(controller.failed)
        choose(.installed(alt.modelID))
        settings.localModels.use(four)
        await controller.waitUntilIdle()
        XCTAssertEqual(settings.localModels.yonma, four.modelID, "不可蓋過驗證期間的新選擇")
        choose(.installed(alt.modelID))
        choose(.builtin)
        await Task.yield()
        XCTAssertNil(settings.localModels.yonma)
        XCTAssertEqual(settings.localModels.sanma, three.modelID)
        choose(.installed(four.modelID))
        choose(.installed(alt.modelID))
        await controller.waitUntilIdle()
        XCTAssertNil(controller.verifying)
        XCTAssertFalse(controller.failed)
        XCTAssertEqual(settings.localModels.yonma, alt.modelID)
        choose(.manage)
        XCTAssertEqual(settings.localModels.yonma, alt.modelID)
        choose(.builtin, three: true)
        XCTAssertEqual(settings.localModels.yonma, alt.modelID)
        XCTAssertNil(settings.localModels.sanma)
        XCTAssertEqual(LocalModelChoice.load(from: defaults), settings.localModels)
    }

    func testModelIdentityPerDecisionAndHardware() throws {
        let source = MiaiSource(name: "Example", url: try XCTUnwrap(URL(string: "https://github.com/example/models")))
        func item(_ title: String, _ version: String, _ request: MiaiHardware, _ device: MiaiHardware) -> LoadedModel {
            let info = MiaiModelInfo(modelID: "new-engine", displayName: title, version: version, players: 4, source: source)
            return LoadedModel(info: info, requested: request, configured: device)
        }
        let first = item("Other model", "7", .cpuAndGPU, .cpuOnly)
        let newer = item("Renamed", "8", .all, .all)
        let cpu = item("Renamed", "8", .cpuOnly, .cpuOnly)
        XCTAssertTrue(first.cpuFallback)
        XCTAssertFalse(cpu.cpuFallback)
        XCTAssertFalse(newer.cpuFallback)
        XCTAssertFalse(item("Renamed", "8", .all, .cpuAndGPU).cpuFallback)
        XCTAssertTrue(item("Renamed", "8", .all, .cpuOnly).cpuFallback)
        var s = BotStatus()
        XCTAssertNil(s.actualTitle)
        XCTAssertNil(s.loadedModel)
        XCTAssertEqual(Mirror(reflecting: s.modelDisplayKey).descendant("key") as? String, "尚未入局")
        s.localAnalysis = .active(first)
        XCTAssertNil(s.loadedModel)
        s.isActive = true
        XCTAssertEqual(s.loadedModel, first)
        s.inference = InferenceOrigin.capture(source: "local-miai4p", host: nil, loaded: s.loadedModel)
        XCTAssertEqual(s.inference?.name, "Other model")
        XCTAssertEqual(s.actualTitle, "Other model · 7")
        s.localAnalysis = .active(newer)
        XCTAssertEqual(s.loadedModel, newer)
        XCTAssertEqual(s.actualTitle, "Other model · 7")
        s.inference = InferenceOrigin.capture(source: "cloud:model-v2", host: "inference.example", loaded: newer)
        XCTAssertEqual(s.inference, .cloud(model: "model-v2", host: "inference.example"))
        XCTAssertEqual(s.actualTitle, "model-v2")
        XCTAssertEqual(s.inference?.name, "model-v2")
        XCTAssertEqual(s.loadedModel, newer)
        s.inference = InferenceOrigin.capture(source: "local", host: "inference.example", loaded: newer)
        XCTAssertEqual(s.inference, .local(newer))
        XCTAssertEqual(s.actualTitle, "Renamed · 8")
        XCTAssertNil(InferenceOrigin.capture(source: "local", host: "cloud", loaded: nil))
        let game = GameStore()
        s.matchLength = .east
        s.inference = .cloud(model: "remote-v9", host: "inference.example")
        game.botStatus = s
        func payload() throws -> [String: Any] {
            let snapshot = NakiStatePayload.gameSnapshot(store: game, accountId: 0)
            XCTAssertTrue(JSONSerialization.isValidJSONObject(snapshot))
            return try XCTUnwrap(snapshot["bot"] as? [String: Any])
        }
        let remote = try payload()
        XCTAssertEqual(remote["model"] as? String, "remote-v9")
        XCTAssertEqual(remote["decisionModel"] as? String, "remote-v9")
        XCTAssertEqual(remote["loadedModel"] as? String, "Renamed · 8")
        XCTAssertEqual(remote["matchLength"] as? String, "east")
        game.botStatus.inference = .local(first)
        XCTAssertEqual(try payload()["decisionModel"] as? String, "Other model · 7")
        XCTAssertEqual(try payload()["loadedModel"] as? String, "Renamed · 8")
        game.clearAfterBotDeleted()
        let empty = try payload()
        XCTAssertEqual(empty["model"] as? String, "")
        for key in ["loadedModel", "decisionModel", "matchLength"] { XCTAssertTrue(empty[key] is NSNull) }
        s.isActive = false
        XCTAssertNil(s.actualTitle)
        XCTAssertNil(s.loadedModel)
        for three in [false, true] {
            let model = LoadedModel.builtin(is3P: three)
            XCTAssertEqual(model.info.modelID, three ? "akagi-sanma-bc" : "mortal")
            XCTAssertEqual(model.info.displayName, three ? "AkagiSanma" : "Mortal")
            XCTAssertEqual(model.info.players, three ? 3 : 4)
            XCTAssertEqual(model.info.version, "MortalSwift 0.6.0")
            XCTAssertEqual(model.info.source.name, "MortalSwift")
            XCTAssertEqual(model.info.source.url.absoluteString, "https://github.com/Sunalamye/MortalSwift/tree/v0.6.0")
            XCTAssertEqual(model.requested, three ? .cpuOnly : .all)
            XCTAssertEqual(model.configured, model.requested)
            var status = BotStatus()
            status.isActive = true
            status.is3P = three
            status.modelName = model.info.modelID
            XCTAssertEqual(status.loadedModel, model)
            status.modelName = BotStatus.cloudOnlyModelName
            XCTAssertNil(status.loadedModel)
        }
    }

    func testReviewRuleSnapshotCannotBeReplaced() async throws {
        let seed = try store()
        let file = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: file) }
        let selection = Selection()
        let chosen = try seed.resolve(.fourPlayerH)
        selection.value.use(chosen)
        let models = LocalModelConfiguration(store: seed) { selection.value }
        let panel = LocalReview()
        let recorded = opening(false) + [draw, ["type":"end_kyoku"], ["type":"end_game"]]
        var legacy = recorded
        legacy[0].removeValue(forKey: MJAIEventKey.matchLength)
        func write(_ rows: [[String: Any]]) throws {
            let data = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            try Data(data.joined(separator: "\n").utf8).write(to: file, options: .atomic)
        }
        XCTAssertNil(try ReplaySupport.rule(nil))
        XCTAssertEqual(try ReplaySupport.rule("south"), .south)
        XCTAssertEqual(try ReplaySupport.rule("east"), .east)
        for bad: Any in ["", "E", "north", true, 2, NSNull()] { XCTAssertThrowsError(try ReplaySupport.rule(bad)) }
        for (events, length) in [(recorded, MatchLength.east as MatchLength?), (legacy, nil)] {
            do {
                _ = try await ReplaySupport.run(events: events, limit: 1, source: "fixture", models: models, length: length)
                XCTFail("Missing or contradictory length was accepted")
            } catch MCPToolError.invalidParameter(let key, _) {
                XCTAssertEqual(key, "length")
            } catch { XCTFail("Unexpected replay failure: \(error)") }
        }
        try write(legacy)
        panel.start(url: file, models: models)
        await panel.waitUntilIdle()
        let first = try XCTUnwrap(panel.lengthPrompt)
        XCTAssertTrue(panel.needsLength)
        XCTAssertFalse(panel.running)
        XCTAssertFalse(panel.complete)
        XCTAssertFalse(panel.failed)
        XCTAssertTrue(panel.steps.isEmpty)
        panel.cancel()
        XCTAssertNil(panel.lengthPrompt)
        panel.specifyLength(.east, for: first)
        XCTAssertFalse(panel.running)
        panel.start(url: file, models: models)
        await panel.waitUntilIdle()
        let second = try XCTUnwrap(panel.lengthPrompt)
        XCTAssertNotEqual(first, second)
        panel.specifyLength(.south, for: first)
        XCTAssertEqual(panel.lengthPrompt, second)
        try Data("file replaced".utf8).write(to: file, options: .atomic)
        panel.specifyLength(.east, for: second)
        XCTAssertFalse(panel.needsLength)
        panel.specifyLength(.south, for: second)
        await panel.waitUntilIdle()
        XCTAssertTrue(panel.complete)
        XCTAssertFalse(panel.failed)
        XCTAssertEqual(panel.matchLength, .east)
        XCTAssertEqual(panel.steps.map(\.id), [3])
        XCTAssertEqual(panel.steps.first?.status.matchLength, .east)
        XCTAssertEqual(panel.steps.first?.status.actualTitle, chosen.info.title)
        try write(recorded)
        panel.start(url: file, models: models)
        await panel.waitUntilIdle()
        XCTAssertNil(panel.lengthPrompt)
        XCTAssertEqual(panel.matchLength, .south)
        XCTAssertEqual(panel.steps.first?.status.matchLength, .south)
        XCTAssertTrue(panel.complete)
        let result = try await ReplaySupport.run(events: legacy, limit: 1, source: "old", models: models, length: .east)
        let output = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(output["length"] as? String, "east")
        let row = try XCTUnwrap((output["decisions"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["engine"] as? String, chosen.info.displayName)
        XCTAssertEqual(row["modelID"] as? String, chosen.modelID)
        XCTAssertEqual(row["version"] as? String, chosen.version)
        XCTAssertEqual(row["source"] as? String, chosen.info.source.name)
        XCTAssertEqual(row["requestedHardware"] as? String, "all")
        XCTAssertEqual(row["configuredHardware"] as? String, "all")
        try write(legacy)
        panel.start(url: file, models: nil)
        await panel.waitUntilIdle()
        XCTAssertFalse(panel.needsLength)
        XCTAssertNil(panel.matchLength)
        XCTAssertTrue(panel.complete)

        // Early recordings used names.count without an is3P flag. The selected
        // four-player table must still request a format, never silently use South.
        legacy[0].removeValue(forKey: "is3P")
        try write(legacy)
        panel.start(url: file, models: models)
        await panel.waitUntilIdle()
        XCTAssertTrue(panel.needsLength)
        panel.cancel()

        // A valid recording without any decisions must fail in the analysis
        // phase, not be reported as a successful empty review.
        var inactive = recorded
        inactive[1]["oya"] = 1
        inactive[2] = ["type":"tsumo", "actor":1, "pai":"?"]
        try write(inactive)
        _ = try await LocalReview.read(file, viewer: nil)
        panel.start(url: file, models: models)
        await panel.waitUntilIdle()
        XCTAssertFalse(panel.running)
        XCTAssertTrue(panel.failed)
        XCTAssertFalse(panel.complete)
        XCTAssertTrue(panel.steps.isEmpty)
    }
}
extension MiaiIntegrationTests {
    func testSelectionFailsWhenInstalledReceiptDisappears() async throws {
        let suite = "naki.tests.miai.\(UUID().uuidString)"
        defer { removeIsolatedSuite(suite) }
        let settings = SettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let location = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: location) }
        let original = try store()
        try fs.copyItem(at: original.directory, to: location)
        let seed = try MiaiModelStore(directory: location)
        let library = MiaiLibrary(store: seed)
        let controller = LocalModelSelection()
        let alt = try seed.resolve(.fourPlayerH)
        settings.localModels.use(try seed.resolve(.fourPlayer))
        await library.waitUntilIdle()
        XCTAssertFalse(library.inspecting)
        XCTAssertTrue(library.installed(players: 4).contains(alt))
        let receipt = location.appendingPathComponent("4p-H-fp32/active/receipt.json")
        try fs.removeItem(at: receipt)
        controller.select(.installed(alt.modelID), is3P: false, library: library, settings: settings)
        XCTAssertEqual(controller.verifying, alt.modelID)
        await controller.waitUntilIdle()
        guard controller.failed else {
            return XCTFail("A vanished receipt must prevent selection and report the verification failure")
        }
        XCTAssertNil(controller.verifying)
        XCTAssertEqual(settings.localModels.yonma, "4p")
        // Refresh keeps the previous inspection visible until its replacement arrives.
        await library.waitUntilIdle()
        XCTAssertFalse(library.installed(players: 4).contains(alt))
        XCTAssertEqual(library.installedCount, 2)
        XCTAssertNotNil(try original.resolve(.fourPlayerH))
        controller.cancel()
        XCTAssertFalse(controller.failed)
    }
}
extension MiaiIntegrationTests {
    func testLocalSelectionDoesNotReadCloudKey() throws {
        let suite = "naki.tests.miai.\(UUID().uuidString)"
        defer { removeIsolatedSuite(suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var reads = 0
        let settings = SettingsStore(defaults: defaults, readCloudKey: {
            reads += 1
            return "test-only-value"
        })
        XCTAssertFalse(settings.cloudInferenceEnabled)
        XCTAssertTrue(settings.cloudConfig.apiKey.isEmpty)
        let installed = try store()
        settings.localModels.use(try installed.resolve(.fourPlayerH))
        settings.localModels.use(try installed.resolve(.threePlayer))
        XCTAssertFalse(settings.cloudConfig.isActive)
        XCTAssertTrue(settings.cloudConfig.apiKey.isEmpty)
        XCTAssertEqual(reads, 0)

        settings.cloudInferenceEnabled = true
        XCTAssertEqual(settings.cloudConfig.apiKey, "test-only-value")
        XCTAssertEqual(settings.cloudConfig.apiKey, "test-only-value")
        XCTAssertEqual(reads, 1)
        settings.cloudInferenceEnabled = false
        XCTAssertTrue(settings.cloudConfig.apiKey.isEmpty)
        XCTAssertEqual(reads, 1)
        XCTAssertFalse(defaults.persistentDomain(forName: suite)?.values.contains {
            ($0 as? String) == "test-only-value"
        } ?? true)
    }
}
