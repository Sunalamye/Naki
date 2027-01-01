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
        let response = try XCTUnwrap(try? MiaiBot.reaction(decision([reach, cut, pass], legal: 3), last: draw, seat: 0, is3P: false), "Valid decision rejected")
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
        let extraction = try XCTUnwrap(try? MiaiBot.reaction(decision([kita], legal: 1), last: draw, seat: 0, is3P: true), "Valid decision rejected")
        XCTAssertEqual(extraction.action?["type"] as? String, "nukidora")
        XCTAssertTrue(extraction.forced)
        XCTAssertEqual(extraction.source, "local-miai3p")
        XCTAssertEqual(extraction.recommendations.map(\.actionType), [.kita])
        let called = try XCTUnwrap(try? MiaiBot.reaction(decision([chi]), last: draw, seat: 0, is3P: false), "Valid decision rejected")
        XCTAssertEqual(called.recommendations.first?.chiVariant, 0)
        XCTAssertEqual(called.recommendations.first?.consumed, ["5sr", "6s"])
        for kind in ["chi","pon"] {
            let last: [String: Any] = ["type":kind,"actor":0]
            let post = try XCTUnwrap(try? MiaiBot.reaction(decision([cut]), last: last, seat: 0, is3P: false), "Valid decision rejected")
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
        XCTAssertEqual(try Data(contentsOf: root), valid)
        do {
            let reopened = try await LocalReview.read(root, viewer: nil)
            XCTAssertEqual(reopened, valid)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && [
            CocoaError.fileReadTooLarge.rawValue, CocoaError.fileReadCorruptFile.rawValue, 3840
        ].contains(error.code) {
            XCTFail("Valid atomic replacement was rejected by the reader (\(error.code))")
        }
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
        var started: XCTestExpectation?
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
                await withCheckedContinuation {
                    waiting = $0
                    started?.fulfill()
                    started = nil
                }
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
        func waitForStandby(_ ready: XCTestExpectation) async throws {
            let result = await XCTWaiter.fulfillment(of: [ready], timeout: 10)
            guard result == .completed else {
                backup.holdsNext = false
                backup.started = nil
                backup.waiting?.resume()
                backup.waiting = nil
                XCTFail("QA_TIMEOUT: standby suspended")
                throw CancellationError()
            }
        }
        defer { backup.waiting?.resume() }
        let bot = MiaiBot(bundled: backup, config: config, seat: 0, is3P: true)
        let start = opening(true)
        XCTAssertEqual(bot.identity, backup.identity)
        let empty = try await bot.react(events: [])
        XCTAssertNil(empty)
        XCTAssertTrue(backup.consumed.isEmpty)
        for boundary in ["end_kyoku","end_game","start_game","reset","cancel","event"] {
            let ready = XCTestExpectation(description: "Standby suspended")
            backup.started = ready
            backup.holdsNext = true
            let first = Task { try await bot.react(events: start) }
            try await waitForStandby(ready)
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
        let ready = XCTestExpectation(description: "Standby suspended")
        backup.started = ready
        backup.holdsNext = true
        let cancelled = Task { try await bot.react(events: [draw]) }
        try await waitForStandby(ready)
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
        for e in start {
            do { _ = try await controller.react(event: e) }
            catch NativeBotError.invalidEvent {
                return XCTFail("Controller rejected the correct viewer in a valid game opening")
            }
        }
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
            let report: Any
            do {
                report = try await ReplaySupport.run(events: legacy, limit: 1, source: "legacy", models: config)
            } catch MCPToolError.invalidParameter {
                return XCTFail("Valid legacy recording with \(three ? 3 : 4) names and a viewer rejected")
            }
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
            let friend = try XCTUnwrap(try? decode([direct(mode)]), "Valid direct mode rejected")
            XCTAssertEqual(friend.mode, mode)
            XCTAssertNil(friend.modeID)
            XCTAssertEqual(friend.length(is3P: three), length)
            XCTAssertNil(friend.length(is3P: !three))
            for id in ids {
                let rule = try XCTUnwrap(try? decode([ranked(id)]), "Valid ranked mode rejected")
                XCTAssertNil(rule.mode)
                XCTAssertEqual(rule.modeID, id)
                XCTAssertEqual(rule.length(is3P: three), length)
                XCTAssertNil(rule.length(is3P: !three))
                XCTAssertEqual(try decode([direct(mode), ranked(id)]).length(is3P: three), length)
                XCTAssertNil(try decode([direct(mode % 2 == 1 ? mode + 1 : mode - 1), ranked(id)]).length(is3P: three))
            }
        }
        XCTAssertTrue(try decode([]).isMissing)
        XCTAssertFalse(try decode([direct(0)]).isMissing)
        XCTAssertFalse(try decode([ranked(1000)]).isMissing)
        XCTAssertFalse(try decode([direct(1), ranked(2)]).isMissing)
        XCTAssertFalse(try decode([direct(9)]).conflicts(is3P: false))
        XCTAssertFalse(try decode([ranked(1000)]).conflicts(is3P: true))
        XCTAssertTrue(try decode([direct(11)]).conflicts(is3P: false))
        XCTAssertTrue(try decode([ranked(2)]).conflicts(is3P: true))
        XCTAssertTrue(try decode([direct(1), ranked(3)]).conflicts(is3P: false))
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
        let toSanma = try opening("b", three: true)
        XCTAssertNil(toSanma[MJAIEventKey.resumesGame], "An unchanged UUID cannot override a table change")
        XCTAssertNil(toSanma[MJAIEventKey.invalidLength])
        XCTAssertNil(MatchLength.read(toSanma))
        XCTAssertEqual(MatchLength.read(try opening("b", mode: 12, three: true)), .south)
        let conflict = try opening("b", mode: 11, ranked: 18, three: true)
        XCTAssertEqual(conflict[MJAIEventKey.invalidLength] as? Bool, true)
        XCTAssertNil(MatchLength.read(conflict))
        XCTAssertEqual(MatchLength.read(try opening("c", ranked: 21, three: true)), .east)
        let toYonma = try opening("c")
        XCTAssertNil(toYonma[MJAIEventKey.resumesGame])
        XCTAssertNil(toYonma[MJAIEventKey.invalidLength])
        XCTAssertNil(MatchLength.read(toYonma))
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

        for (key, mode, ranked, sanma) in [("event", nil, 777, false), ("one", 0, nil, false),
                                          ("custom", 77, 782, true)] as [(String, Int?, Int?, Bool)] {
            let first = try opening(key, mode: mode, ranked: ranked, three: sanma)
            XCTAssertNil(first[MJAIEventKey.invalidLength])
            XCTAssertNil(MatchLength.read(first))
            bridge.reset()
            let again = try opening(key, mode: mode, ranked: ranked, three: sanma)
            XCTAssertEqual(again[MJAIEventKey.resumesGame] as? Bool, true)
            XCTAssertNil(again[MJAIEventKey.invalidLength], key)
            XCTAssertNil(MatchLength.read(again))
            let changed = try opening(key, ranked: 999, three: sanma)
            XCTAssertEqual(changed[MJAIEventKey.invalidLength] as? Bool, true)
            let missing = try opening(key, three: sanma)
            XCTAssertNil(missing[MJAIEventKey.invalidLength])
            XCTAssertNil(try opening(key, ranked: 999, three: sanma)[MJAIEventKey.invalidLength])
            let wrongTable = try opening(key, mode: sanma ? 2 : 11, three: sanma)
            XCTAssertEqual(wrongTable[MJAIEventKey.invalidLength] as? Bool, true)
            let badTable = try opening(key, ranked: sanma ? 3 : 17, three: sanma)
            XCTAssertEqual(badTable[MJAIEventKey.invalidLength] as? Bool, true)
            let corrupt = try opening(key, bad: true, three: sanma)
            XCTAssertEqual(corrupt[MJAIEventKey.invalidLength] as? Bool, true)
            let authoritative = try opening(key, mode: sanma ? 12 : 2, three: sanma)
            XCTAssertEqual(MatchLength.read(authoritative), .south)
            XCTAssertNil(authoritative[MJAIEventKey.invalidLength])
            XCTAssertEqual(try opening(key, ranked: 999, three: sanma)[MJAIEventKey.invalidLength] as? Bool, true)
        }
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
        weak var forwarding: NakiRuntime?
        var expected = 2
        nonisolated deinit {}
        func botDidRespond() {
            count += 1
            forwarding?.botDidRespond()
            if count == expected { completed.fulfill() }
        }
        func botDidReset() {
            forwarding?.botDidReset()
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
            XCTAssertEqual(result, .completed, "QA_TIMEOUT: bot responses", file: file, line: line)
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
        XCTAssertTrue(controller.isVerifying)
        XCTAssertTrue(controller.showsProgress(inspecting: false))
        XCTAssertTrue(controller.showsProgress(inspecting: true))
        XCTAssertNil(settings.localModels.sanma)
        await controller.waitUntilIdle()
        XCTAssertEqual(settings.localModels.sanma, three.modelID)
        XCTAssertNil(controller.verifying, "驗證成功後必須解除選單鎖定")
        XCTAssertFalse(controller.isVerifying)
        XCTAssertTrue(controller.showsProgress(inspecting: true))
        XCTAssertFalse(controller.showsProgress(inspecting: false))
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
extension MiaiIntegrationTests {
    func testLengthResyncReplacesTimerAndConsultsOnlyCurrentLiveOffer() async throws {
        XCTAssertTrue(SettingsStore.isTestHost)
        let operations = LiqiOperationStore.shared
        operations.reset()
        let runtime = NakiRuntime()
        let host = runtime.coordinator
        let responses = OpeningResponses()
        responses.expected = 3
        responses.forwarding = runtime
        host.observer = responses
        let game = runtime.store
        var configReads = 0
        host.bot.localModels = nil
        // Reaching the cloud policy is observable without credentials or network traffic.
        host.bot.cloudConfigProvider = { configReads += 1; return nil }
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in
            sends += 1
            operations.markCurrentHandled()
            return .failure("test transport")
        }
        let engine = runtime.configureAutoPlayEngine(sender: sender)
        defer {
            engine.stop()
            host.eventStream.stopConsumer()
            host.deleteBot()
            operations.reset()
        }
        game.autoPlayMode = .auto
        game.isConnected = true
        var events = opening(false) + [draw]
        events[0][MJAIEventKey.matchLength] = nil
        let offer = operations.record(seat: 0, operations: [.init(type: .discard)], timeFixed: 30_000,
                                      contextTile: "2s", source: "ActionDealTile")
        events[2][MJAIEventKey.oplistSequence] = offer.sequence
        host.eventStream.startNewGame()
        let scope = try XCTUnwrap(host.eventStream.matchScope)
        try host.createBot(playerId: 0, is3P: false)
        for event in events {
            host.eventStream.emit(event)
            _ = try await host.process(event: event)
        }
        XCTAssertEqual(game.recommendationsOplistSequence, offer.sequence)
        let first = try XCTUnwrap(game.recommendations.first)
        XCTAssertEqual(configReads, 1)
        let job = try await startDecision(engine) { await engine.runCycle(now: offer.capturedAt) }
        defer { job.cancel() }
        let shown = try XCTUnwrap(game.autoPlayCountdown)
        await host.specifyLength(.east, for: scope)
        XCTAssertNil(game.autoPlayCountdown)
        XCTAssertNil(engine.countdown)
        let done = await XCTWaiter.fulfillment(of: [responses.completed], timeout: 20)
        XCTAssertEqual(done, .completed, "QA_TIMEOUT: resync")
        XCTAssertEqual(responses.count, 3)
        XCTAssertEqual(host.eventStream.matchLength, .east)
        XCTAssertEqual(game.recommendations.first?.tile, first.tile)
        XCTAssertEqual(game.recommendationsOplistSequence, offer.sequence)
        XCTAssertEqual(configReads, 2)
        let cycle = await job.value
        XCTAssertEqual(cycle.outcome, .notSent(reason: "cancelled"))
        XCTAssertEqual(sends, 0)
        XCTAssertFalse(engine.cancelCountdown(shown.id))
        let fresh = try await startDecision(engine) { await engine.runCycle() }
        defer { fresh.cancel() }
        let replacement = try XCTUnwrap(game.autoPlayCountdown)
        XCTAssertNotEqual(replacement.id, shown.id)
        XCTAssertEqual(replacement.sequence, shown.sequence)
        XCTAssertTrue(engine.cancelCountdown(replacement.id))
        _ = await fresh.value
        XCTAssertEqual(sends, 0)
        await host.resyncBot()
        let replayed = await XCTWaiter.fulfillment(of: [responses.completed], timeout: 20)
        XCTAssertEqual(replayed, .completed, "QA_TIMEOUT: history")
        XCTAssertEqual(configReads, 2, "普通重連重播不得再次詢問雲端")
    }
}
extension MiaiIntegrationTests {
    func testOnlyMatchingTailCanRemainLiveDuringRuleChange() throws {
        let folder = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: folder) }
        let stream = MJAIEventStream(recorder: GameRecorder(directory: folder))
        let store = LiqiOperationStore()
        stream.startNewGame()
        let first = store.record(seat: 0, operations: [.init(type: .discard)])
        XCTAssertEqual(stream.historyCount(reconsidering: first), 0)
        for event in opening(false) { stream.emit(event) }
        var event = draw
        let other = store.record(seat: 1, operations: [.init(type: .discard)])
        event[MJAIEventKey.oplistSequence] = other.sequence
        stream.emit(event)
        XCTAssertEqual(stream.historyCount(reconsidering: other), 3)
        let current = store.record(seat: 0, operations: [.init(type: .discard)])
        event[MJAIEventKey.oplistSequence] = current.sequence
        stream.emit(event)
        XCTAssertEqual(stream.historyCount(reconsidering: first), 4)
        XCTAssertEqual(stream.historyCount(reconsidering: nil), 4)
        XCTAssertEqual(stream.historyCount(reconsidering: current), 3)
        stream.emit(["type":"dora", "dora_marker":"P"])
        XCTAssertEqual(stream.historyCount(reconsidering: current), 5)
    }
}
extension MiaiIntegrationTests {
    private func recordingFile(_ rows: [[String: Any]]) throws -> URL {
        let file = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lines = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try Data(lines.joined(separator: "\n").utf8).write(to: file, options: .atomic)
        return file
    }

    func testReviewReasksTemporaryLengthAndRefusesMalformedMetadata() async throws {
        let seed = try store()
        let selection = Selection()
        selection.value.use(try seed.resolve(.fourPlayerH))
        let models = LocalModelConfiguration(store: seed) { selection.value }
        var rows = opening(false) + [draw, ["type": "end_kyoku"], ["type": "end_game"]]
        rows[0][MJAIEventKey.temporaryLength] = true
        let file = try recordingFile(rows)
        defer { try? fs.removeItem(at: file) }
        let original = try Data(contentsOf: file)
        let panel = LocalReview()
        panel.start(url: file, models: models)
        await panel.waitUntilIdle()
        XCTAssertTrue(panel.needsLength)
        XCTAssertFalse(panel.complete)
        if let prompt = panel.lengthPrompt {
            panel.specifyLength(.east, for: prompt)
            await panel.waitUntilIdle()
            XCTAssertTrue(panel.complete)
            XCTAssertEqual(panel.matchLength, .east)
            XCTAssertEqual(panel.steps.first?.status.matchLength, .east)
        }
        do {
            _ = try await ReplaySupport.run(events: rows, limit: 0, source: "temporary", models: models)
            XCTFail("A previous live answer must not silently select the review rule")
        } catch MCPToolError.invalidParameter(let key, let expected) {
            XCTAssertEqual(key, "length")
            XCTAssertTrue(expected.contains("east") && expected.contains("south"))
        }
        var observed: [MatchLength?] = []
        do {
            _ = try await ReplaySupport.run(events: rows, limit: 0, source: "provisional", models: models,
                                            length: .east) { _, status, _ in observed.append(status.matchLength) }
        } catch { XCTFail("A provisional rule must be replaceable. \(error)") }
        XCTAssertEqual(observed, [.east])
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertNil(try ReplaySupport.recordedRule(in: rows))
        var fixed = rows
        fixed[0][MJAIEventKey.temporaryLength] = false
        XCTAssertEqual(try ReplaySupport.recordedRule(in: fixed), .south)
        fixed[0][MJAIEventKey.temporaryLength] = nil
        XCTAssertEqual(try ReplaySupport.recordedRule(in: fixed), .south)
        for key in [MJAIEventKey.temporaryLength, MJAIEventKey.matchLength] {
            var misplaced = rows
            misplaced[1][key] = misplaced[0][key]
            XCTAssertThrowsError(try ReplaySupport.recordedRule(in: misplaced))
        }
        var incomplete = rows
        incomplete[0][MJAIEventKey.matchLength] = nil
        XCTAssertThrowsError(try ReplaySupport.recordedRule(in: incomplete))
        for bad in [0, 1, "true", NSNull()] as [Any] {
            var invalid = rows
            invalid[0][MJAIEventKey.temporaryLength] = bad
            do {
                _ = try await ReplaySupport.run(events: invalid, limit: 0, source: "bad")
                XCTFail("A non-boolean marker was accepted")
            } catch MCPToolError.invalidParameter(let key, _) { XCTAssertEqual(key, "file") }
        }
    }

    func testLocalReviewFallsBackForSnapshotThenResumesAtCompleteHand() async throws {
        let seed = try store()
        for sanma in [false, true] {
            let players = sanma ? 3 : 4
            let selection = Selection()
            let model = try seed.resolve(sanma ? .threePlayer : .fourPlayerH)
            selection.value.use(model)
            let models = LocalModelConfiguration(store: seed) { selection.value }
            var rows = opening(sanma)
            rows[1][MJAIEventKey.fromSnapshot] = true
            rows[1][MJAIEventKey.snapshotState] = [
                "indexPlayer":0, "zhenting":false, "leftTileCount":30,
                "rivers":Array(repeating: ["E"], count: players), "riichiSeats":[Int]()
            ] as [String: Any]
            let end = ["type":"end_kyoku"]
            var next = opening(sanma)[1]
            next["kyoku"] = 2
            rows += [draw, end, next, draw, end, ["type":"end_game"]]
            let file = try recordingFile(rows)
            defer { try? fs.removeItem(at: file) }
            let original = try Data(contentsOf: file)
            XCTAssertThrowsError(try MiaiReplay.validate(original, players: players)) {
                XCTAssertEqual($0 as? ReplayError, .unsupportedSnapshot(line: 2))
            }
            do {
                let reopened = try await LocalReview.read(file, viewer: 0)
                XCTAssertEqual(reopened, original)
            } catch { XCTFail("Valid matching seat rejected: \(error)") }
            do {
                _ = try await LocalReview.read(file, viewer: 1)
                XCTFail("Accepted a conflicting viewer on a snapshot")
            } catch { XCTAssertTrue(error is ReplayError || error is NativeBotError) }
            var second = opening(sanma, seat: 1)
            second[1]["kyoku"] = 2
            second[1][MJAIEventKey.fromSnapshot] = true
            var state = try XCTUnwrap(rows[1][MJAIEventKey.snapshotState] as? [String: Any])
            state["indexPlayer"] = 1
            second[1][MJAIEventKey.snapshotState] = state
            second += [["type":"tsumo", "actor":1, "pai":"2s"], end, ["type":"end_game"]]
            let secondFile = try recordingFile(second)
            defer { try? fs.removeItem(at: secondFile) }
            do {
                let data = try await LocalReview.read(secondFile, viewer: nil)
                XCTAssertEqual(data, try Data(contentsOf: secondFile))
            } catch { XCTFail("A nonzero recorded seat must not default to zero: \(error)") }
            var legacy = second
            legacy[0]["id"] = nil
            let legacyFile = try recordingFile(legacy)
            defer { try? fs.removeItem(at: legacyFile) }
            do {
                let legacyData = try await LocalReview.read(legacyFile, viewer: 1)
                XCTAssertEqual(legacyData, try Data(contentsOf: legacyFile))
            } catch { XCTFail("Explicit viewer must recover a legacy snapshot: \(error)") }
            do {
                _ = try await LocalReview.read(legacyFile, viewer: nil)
                XCTFail("A missing seat requires a viewer")
            } catch { XCTAssertTrue(error is ReplayError || error is NativeBotError) }
            for mode in [nil, models] {
                let review = LocalReview()
                review.start(url: file, models: mode)
                await review.waitUntilIdle()
                XCTAssertTrue(review.complete, "snapshot replay \(players)")
                XCTAssertFalse(review.failed)
                XCTAssertEqual(review.steps.map(\.id), [3, 6])
                XCTAssertEqual(review.steps.first?.status.actualTitle, LoadedModel.builtin(is3P: sanma).info.title)
                if mode != nil {
                    XCTAssertEqual(review.steps.first?.status.localAnalysis, .snapshot(model.modelID))
                    XCTAssertEqual(review.steps.last?.status.actualTitle, model.info.title)
                }
            }
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
    }
}
extension MiaiIntegrationTests {
    func testPreferenceDamageIsSeparateFromModelFailure() async throws {
        let suite = "naki.tests.miai.\(UUID().uuidString)"
        defer { removeIsolatedSuite(suite) }
        let settings = SettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let location = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: location) }
        try fs.copyItem(at: store().directory, to: location)
        let seed = try MiaiModelStore(directory: location)
        let prefs = location.appendingPathComponent("preferences.json")
        let damaged = Data("broken".utf8)
        try damaged.write(to: prefs, options: .atomic)
        let library = MiaiLibrary(store: seed)
        let controller = LocalModelSelection()
        let alt = try seed.resolve(.fourPlayerH)
        settings.localModels.use(try seed.resolve(.fourPlayer))
        await library.waitUntilIdle()
        XCTAssertTrue(library.settingsFailed)
        XCTAssertTrue(library.canRepairPreferences)
        XCTAssertEqual(library.installedCount, 3)
        controller.select(.installed(alt.modelID), is3P: false, library: library, settings: settings)
        await controller.waitUntilIdle()
        XCTAssertFalse(controller.failed, "A preference error must not be labelled as a broken model")
        XCTAssertNil(controller.verifying)
        XCTAssertEqual(settings.localModels.yonma, "4p")
        XCTAssertEqual(try Data(contentsOf: prefs), damaged)
        library.repairPreferences()
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(library.preserved)), damaged)
        XCTAssertFalse(library.settingsFailed)
        XCTAssertEqual(try seed.preferences().hardware, .all)
        XCTAssertEqual(settings.localModels.yonma, "4p")
        controller.select(.installed(alt.modelID), is3P: false, library: library, settings: settings)
        await controller.waitUntilIdle()
        XCTAssertFalse(controller.failed)
        XCTAssertEqual(settings.localModels.yonma, alt.modelID)
        await library.waitUntilIdle()
    }

    func testReviewRejectsBrokenRestorationBeforeAnyDecision() async throws {
        let state: [String: Any] = ["indexPlayer":0, "zhenting":false, "leftTileCount":30,
                                    "rivers":[["E"], ["N"], ["S"]], "riichiSeats":[Int]()]
        var rows = opening(true)
        rows[1][MJAIEventKey.fromSnapshot] = true
        rows[1][MJAIEventKey.snapshotState] = state
        rows += [draw, ["type":"end_kyoku"], opening(true)[1], draw, ["type":"end_kyoku"], ["type":"end_game"]]
        func reject(_ rows: [[String:Any]], _ reason: String) async throws {
            let url = try recordingFile(rows)
            defer { try? fs.removeItem(at: url) }
            do {
                _ = try await LocalReview.read(url, viewer: nil)
                XCTFail("File validation accepted \(reason)")
            } catch { XCTAssertTrue(error is ReplayError || error is NativeBotError, "\(reason) \(error)") }
            var seen = [Int]()
            do {
                _ = try await ReplaySupport.run(events: rows, limit: 1, source: "test") { index, _, _ in seen.append(index) }
                XCTFail("MCP accepted \(reason)")
            } catch { XCTAssertTrue(error is ReplayError || error is NativeBotError, "\(reason) \(error)") }
            XCTAssertEqual(seen, [], reason)
        }
        try await reject(Array(rows.dropLast()), "missing end")
        for (key, value): (String, Any) in [(MJAIEventKey.fromSnapshot, true), (MJAIEventKey.snapshotState, state),
                                             (MJAIEventKey.snapshotConsumed, [])] {
            var orphan = rows
            orphan[1][MJAIEventKey.fromSnapshot] = nil
            orphan[1][MJAIEventKey.snapshotState] = nil
            orphan[1][key] = value
            try await reject(orphan, "orphan \(key)")
        }
        for (index, key, value): (Int, String, Any?) in [
            (1,MJAIEventKey.fromSnapshot,1), (1,MJAIEventKey.fromSnapshot,nil), (1,MJAIEventKey.snapshotState,nil),
            (1,MJAIEventKey.snapshotConsumed,["E"]), (2,MJAIEventKey.snapshotState,state),
            (1,"tehais",[["1p"],[],[]]), (4,"kyoku",0), (4,"tehais",[["E"],[],[]]),
            (5,MJAIEventKey.fromSnapshot,true), (1,"dora_marker","Z")
        ] {
            var bad = rows
            bad[index][key] = value
            try await reject(bad, "\(index) \(key)")
        }
        for (key, value): (String, Any) in [
            ("indexPlayer",false), ("zhenting",0), ("leftTileCount",true), ("leftTileCount",56),
            ("rivers",[["bad"],[],[]]), ("riichiSeats",[true]), ("riichiSeats",[0,0])
        ] {
            var bad = rows
            var info = state
            info[key] = value
            bad[1][MJAIEventKey.snapshotState] = info
            try await reject(bad, key)
        }
    }
}
extension MiaiIntegrationTests {
    func testManualPassClearsOnlyTheMatchingCancelledSidebar() async throws {
        let operations = LiqiOperationStore.shared
        operations.reset()
        let game = GameStore()
        let host = NakiWebCoordinator(store: game)
        let bridge = host.websocketHandler.majsoulBridge
        defer { host.deleteBot(); operations.reset() }
        try host.createBot(playerId: 0, is3P: false)
        for event in opening(false) { _ = try await host.process(event: event) }
        let offer = operations.record(seat: 0, operations: [.init(type: .ankan)], source: "ActionDealTile")
        XCTAssertTrue(operations.cancelAutomatic(offer.sequence))
        var decision = draw
        decision[MJAIEventKey.oplistSequence] = offer.sequence
        _ = try await host.process(event: decision)
        XCTAssertEqual(game.recommendationsOplistSequence, offer.sequence)
        XCTAssertTrue(game.botStatus.canKan)
        XCTAssertTrue(game.awaitingPlayer)
        let hand = game.tehaiTiles
        let action = LiqiRequestBuilder.cancel(channel: .selfOperation)
        func send(_ id: UInt16) {
            let frame = Data(LiqiEncoder.encodeRequest(method: action.method, fields: action.fields, msgId: id))
            _ = bridge.observeOutgoing(frame, socketId: 4)
        }
        func respond(_ id: UInt16, ok: Bool) {
            let error = LiqiField.message(field: 1, fields: [.int(field: 1, value: ok ? 0 : 7)])
            let frame = Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: id, method: "",
                                                        payload: LiqiEncoder.encodeFields([error])))
            _ = bridge.parse(frame, socketId: 4)
        }
        func timer(_ sequence: UInt64) -> AutoPlayCountdown {
            .init(id: UUID(), sequence: sequence, action: .none, tile: "", duration: 2, start: .now)
        }
        game.autoPlayCountdown = timer(offer.sequence)
        host.passAccepted(offer.sequence)
        XCTAssertFalse(game.recommendations.isEmpty, "An unconfirmed pass is still actionable")
        XCTAssertNotNil(game.autoPlayCountdown)
        send(16)
        respond(16, ok: false)
        XCTAssertEqual(operations.pending?.sequence, offer.sequence)
        XCTAssertTrue(game.awaitingPlayer)
        XCTAssertFalse(game.recommendations.isEmpty)
        send(17)
        send(18)
        respond(17, ok: true)
        XCTAssertNil(game.autoPlayCountdown)
        XCTAssertNil(operations.pending)
        XCTAssertFalse(game.awaitingPlayer)
        XCTAssertTrue(game.statusMessage.isEmpty)
        XCTAssertFalse(game.botStatus.canKan)
        XCTAssertTrue(game.recommendations.isEmpty)
        XCTAssertNil(game.recommendationsOplistSequence)
        XCTAssertNil(host.bot.lastRecommendationsOplistSequence)
        XCTAssertTrue(host.bot.lastRecommendations.isEmpty)
        XCTAssertNil(game.botStatus.inference)
        XCTAssertEqual(game.tehaiTiles, hand)
        XCTAssertTrue(game.botStatus.isActive)
        let newer = operations.record(seat: 0, operations: [.init(type: .discard)])
        game.apply(controller: host.bot)
        XCTAssertTrue(game.botStatus.canDiscard)
        game.statusMessage = "newer"
        respond(18, ok: true)
        XCTAssertEqual(operations.pending?.sequence, newer.sequence)
        XCTAssertTrue(game.botStatus.canDiscard)
        XCTAssertEqual(game.statusMessage, "newer")
        operations.markCurrentHandled()
        game.autoPlayCountdown = timer(offer.sequence)
        host.passAccepted(offer.sequence)
        XCTAssertEqual(game.autoPlayCountdown?.sequence, offer.sequence, "A stale acknowledgment must have no effect")
        host.passAccepted(newer.sequence)
        XCTAssertEqual(game.autoPlayCountdown?.sequence, offer.sequence, "A different countdown keeps its own lifetime")
        XCTAssertFalse(operations.acceptManualPass(newer.sequence))
        XCTAssertFalse(operations.acceptManualPass(offer.sequence))
    }
}
extension MiaiIntegrationTests {
    func testRestoredHandsRequireCompatibleMeldsAndAvailableTiles() throws {
        typealias Event = [String: Any]
        let flag = MJAIEventKey.fromSnapshot
        let consumed = MJAIEventKey.snapshotConsumed
        let state = MJAIEventKey.snapshotState
        let pon: Event = ["type":"pon", flag:true, "actor":0, "target":1, "pai":"E", "consumed":["E","E"]]
        let other: Event = ["type":"pon", flag:true, "actor":1, "target":2, "pai":"S", "consumed":["S","S"]]
        let kan: Event = ["type":"ankan", flag:true, "actor":2, "consumed":["F","F","F","F"]]
        let dora: Event = ["type":"dora", flag:true, "dora_marker":"7s"]
        let tsumo: Event = ["type":"tsumo", flag:true, "actor":0, "pai":"8p"]
        let hand = ["1p","2p","3p","4p","5p","6p","7p","8s","9s","N"]
        func validate(_ prefix: [Event], _ tiles: [String], taken: [String]? = ["E","E"],
                      turn: Int = 0, rivers: [[String]] = [[],["E"],["S"]]) throws {
            var rows = opening(true)
            rows[1][flag] = true
            rows[1][state] = ["indexPlayer":turn, "zhenting":false, "leftTileCount":19,
                               "rivers":rivers, "riichiSeats":[Int]()] as Event
            rows[1][consumed] = taken
            let hidden = Array(repeating: "?", count: 13)
            rows[1]["tehais"] = [tiles, hidden, hidden]
            rows += prefix + [draw, ["type":"end_kyoku"], ["type":"end_game"]]
            try ReplaySnapshot.validate(rows, players: 3, seat: 0)
        }
        // A four-player chi may leave a discard pending on the restored seat.
        // The same eleven tiles cannot be used with a different active seat or an extra draw.
        let chi: Event = ["type":"chi", flag:true, "actor":0, "target":3, "pai":"3s", "consumed":["1s","2s"]]
        func chiOpening(turn: Int, drawn: Bool) throws {
            var rows = opening(false)
            rows[1][flag] = true
            rows[1][state] = ["indexPlayer":turn, "zhenting":false, "leftTileCount":34,
                               "rivers":[[],["W"],[],["3s"]], "riichiSeats":[1]] as Event
            rows[1][consumed] = ["1s","2s"]
            let hidden = Array(repeating: "?", count: 13)
            rows[1]["tehais"] = [hand + ["9p"], hidden, hidden, hidden]
            rows.append(chi)
            if drawn { rows.append(tsumo) }
            rows += [["type":"dahai", "actor":0, "pai":"9p", "tsumogiri":false],
                     ["type":"end_kyoku"], ["type":"end_game"]]
            try ReplaySnapshot.validate(rows, players: 4, seat: 0)
        }
        XCTAssertNoThrow(try chiOpening(turn: 0, drawn: false))
        XCTAssertThrowsError(try chiOpening(turn: 1, drawn: false))
        XCTAssertThrowsError(try chiOpening(turn: 0, drawn: true))
        // A call may consume a tile that is also recorded in the target's river.
        let stand = hand + ["1s", "2s", "3s"]
        XCTAssertNoThrow(try validate([], stand, taken: nil))
        XCTAssertNoThrow(try validate([], stand, taken: []))
        XCTAssertThrowsError(try validate([], stand, taken: ["E"]))
        XCTAssertThrowsError(try validate([tsumo], stand, taken: nil, rivers: [["8p","8p"],["8p","8p"],[]]))
        XCTAssertThrowsError(try validate([], stand, taken: nil, rivers: [["1s","1s","1s"],[],[]]))
        XCTAssertThrowsError(try validate([pon, dora], hand, rivers: [[],[],["7s","7s","7s","7s"]]))
        XCTAssertNoThrow(try validate([pon, other, kan, dora], hand))
        XCTAssertNoThrow(try validate([pon], hand + ["E"]))
        XCTAssertNoThrow(try validate([pon], hand, rivers: [[],["E","E"],[]]))
        XCTAssertThrowsError(try validate([pon], hand, rivers: [[],["E","E","E"],[]]))
        let multi: [Event] = ["N","P","W","C"].map { tile in
            ["type":"pon", flag:true, "actor":1, "target":2, "pai":tile, "consumed":[tile,tile]] as Event
        }
        XCTAssertNoThrow(try validate([pon] + multi, hand))
        XCTAssertThrowsError(try validate([pon, other] + multi, hand))
        XCTAssertNoThrow(try validate([pon] + Array(repeating: dora, count: 4), hand))
        XCTAssertThrowsError(try validate([pon, kan, dora, tsumo], hand + ["N"]))
        var ownKan = kan
        ownKan["actor"] = 0
        XCTAssertThrowsError(try validate([ownKan], hand + ["9p"], taken: ["F","F","F","F"]))
        XCTAssertNoThrow(try validate([other, kan, dora, tsumo], hand + ["1s","2s","3s"], taken: []))
        XCTAssertNoThrow(try validate([pon], hand + ["5pr"], rivers: [[],[],[]]))
        XCTAssertThrowsError(try validate([pon], hand, taken: nil))
        XCTAssertThrowsError(try validate([pon], hand, taken: ["E"]))
        XCTAssertThrowsError(try validate([pon], hand, taken: ["E","E","E"]))
        XCTAssertThrowsError(try validate([pon], hand + ["E"], turn: 1))
        XCTAssertThrowsError(try validate([pon], hand + ["E"], rivers: [["E"], ["E"], []]))
        XCTAssertThrowsError(try validate([pon], hand, rivers: [[], [], ["9p","9p","9p","9p","9p"]]))
        XCTAssertThrowsError(try validate([pon, other], hand, rivers: [["S","S"], ["E"], []]))
        XCTAssertNoThrow(try validate([pon], hand, rivers: [["5pr","5p","5p"], [], []]))
        XCTAssertThrowsError(try validate([pon], hand, rivers: [["5pr","5p","5p","5p"], [], []]))
        XCTAssertThrowsError(try validate([pon], hand + ["8p","8p"]))
        XCTAssertThrowsError(try validate([pon, other, other], hand))
        XCTAssertThrowsError(try validate([pon, dora, other], hand))
        XCTAssertThrowsError(try validate([pon, tsumo, dora], hand))
        XCTAssertThrowsError(try validate([pon, tsumo, tsumo], hand))
        XCTAssertThrowsError(try validate([pon] + Array(repeating: dora, count: 5), hand))
        // Distinct markers isolate the five-indicator limit from the four-copies check.
        let extraIndicators: [Event] = ["2s", "3s", "4s", "6s", "7s"].map {
            ["type":"dora", flag:true, "dora_marker":$0] as Event
        }
        XCTAssertNoThrow(try validate([pon] + extraIndicators.prefix(4), hand))
        XCTAssertThrowsError(try validate([pon] + extraIndicators, hand))
        XCTAssertThrowsError(try validate([pon, ["type":"dora", flag:true, "dora_marker":"?"]], hand))
        XCTAssertThrowsError(try validate([pon, ["type":"tsumo", flag:true, "actor":1, "pai":"1s"]], hand))
        XCTAssertThrowsError(try validate([pon, ["type":"tsumo", flag:true, "actor":0, "pai":"?"]], hand))
        for (key, value): (String, Any?) in [
            ("target", false), ("target", 0), ("target", 3), ("actor", true), ("actor", -1),
            ("pai", nil), ("pai", "S"), ("type", "chi"), ("type", "ankan"), ("type", "dahai"),
            (state, [:]), (consumed, []), ("consumed", ["E","?"]), ("consumed", ["E","E","?"]),
            (flag, false), (flag, 1)
        ] {
            var invalid = pon
            invalid[key] = value
            XCTAssertThrowsError(try validate([invalid], hand), key)
        }
        var badKan = kan
        badKan["target"] = 0
        XCTAssertThrowsError(try validate([pon, badKan], hand))
        badKan["target"] = nil
        badKan["pai"] = "F"
        XCTAssertThrowsError(try validate([pon, badKan], hand))
    }
}
