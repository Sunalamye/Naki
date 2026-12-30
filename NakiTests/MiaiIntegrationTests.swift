import XCTest
import SwiftUI
import MiaiCoreML
import MiaiReplay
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
            ["type": "start_game", "id": seat, "names": Array(repeating: "", count: players), "is3P": sanma],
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
        XCTAssertFalse(settings.localModels.eastOnly)
        let store = try store()
        settings.localModels.use(try store.resolve(.fourPlayer))
        settings.localModels.use(try store.resolve(.threePlayer))
        settings.localModels.eastOnly = true
        let next = SettingsStore(defaults: defaults)
        XCTAssertEqual(next.localModels.modelID(is3P: true), "3p")
        XCTAssertEqual(next.localModels.modelID(is3P: false), "4p")
        XCTAssertTrue(next.localModels.eastOnly)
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
        next.localModels.useBundled(is3P: true)
        XCTAssertNil(next.localModels.sanma)
        defaults.set(Data([255]), forKey: "naki.ai.local-models.v1")
        XCTAssertEqual(LocalModelChoice.load(from: defaults), LocalModelChoice())
        XCTAssertEqual(defaults.string(forKey: "unrelated"), "original")
    }

    func testSettingsShowsRulesOnlyWithASelectedModel() throws {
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
                XCTAssertGreaterThan(normal, 100)
                runtime.settings.localModels.use(try fixture.resolve(.threePlayer))
                let sanma = try height(locale, width: width)
                XCTAssertGreaterThan(sanma, normal + 24)
                runtime.settings.localModels.useBundled(is3P: true)
                runtime.settings.localModels.use(try fixture.resolve(.fourPlayerH))
                let yonma = try height(locale, width: width)
                XCTAssertGreaterThan(yonma, normal + 24)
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
            for event in opening(sanma) { _ = try await controller.react(event: event) }
            XCTAssertEqual(controller.botState.localAnalysis, .active(variant.rawValue, cpuFallback: false))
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
            _ = try await controller.react(event: ["type":"end_kyoku"])
            XCTAssertTrue(controller.lastRecommendations.isEmpty)
            _ = try await controller.react(event: opening(sanma)[1])
            XCTAssertEqual(controller.botState.localAnalysis, .bundled)
            _ = try await controller.react(event: offered, requireLiveAuthorization: true)
            XCTAssertEqual(controller.lastDecisionSource, sanma ? "local-akagi3p" : "local")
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
                models: LocalModelConfiguration(store: store) { choice.value }) { index, status, rows in
                XCTAssertEqual(status.modelName, "Miai " + variant.rawValue, "line \(index + 1)")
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
        XCTAssertEqual(controller.botState.localAnalysis, .active("3p", cpuFallback: false))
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
            let round = Mirror(reflecting: bot).descendant("round", "some")
            XCTAssertEqual(round != nil, boundary == "event", boundary)
            XCTAssertNil(Mirror(reflecting: bot).descendant("pending", "some"))
            switch boundary {
            case "event":
                XCTAssertEqual(bot.state, .active("3p", cpuFallback: false))
                XCTAssertEqual(bot.identity.name, "miai-3p")
                XCTAssertEqual(bot.identity.displayName, "Miai 3p")
                XCTAssertTrue(bot.identity.supports3P)
                XCTAssertTrue(bot.identity.isLocal)
            case "cancel": XCTAssertEqual(bot.state, .unavailable("3p"))
            default: XCTAssertEqual(bot.state, .bundled, boundary)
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
        XCTAssertEqual(bot.state, .bundled)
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
        XCTAssertEqual(controller.botState.localAnalysis, .active("4p-H", cpuFallback: false))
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
            status.localAnalysis = .active(id, cpuFallback: false)
            XCTAssertEqual(display(status), "Miai %@")
            status.localAnalysis = .active(id, cpuFallback: true)
            XCTAssertEqual(display(status), "Miai %@ · CPU")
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
        XCTAssertEqual(controller.botState.localAnalysis, .active("3p", cpuFallback: false))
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
