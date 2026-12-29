import JavaScriptCore
import XCTest

@testable import Naki

/// `WebSession.syncHighlight` 實際送給頁面的腳本。牌面染色已移交插件，這裡只鎖發布內容。
@MainActor
final class WebSessionHighlightPublishTests: XCTestCase {

    nonisolated deinit {}

    private func rec(_ action: Recommendation.ActionType, _ tile: String = "") -> Recommendation {
        Recommendation(tile: tile.isEmpty ? action.rawValue : tile, probability: 0.9, actionType: action)
    }

    private func snapshot(_ types: [LiqiOperationType], combination: [String] = []) -> LiqiOperationSnapshot {
        LiqiOperationSnapshot(
            sequence: 7, seat: 0,
            operations: types.map { LiqiOperation(rawType: $0.rawValue, combination: combination) },
            timeAdd: 0, timeFixed: 300, contextTile: "3m", source: "test", capturedAt: Date())
    }

    private func script(show: Bool = true,
                        _ recs: [Recommendation],
                        tehai: [String] = [],
                        tsumo: String? = nil,
                        snapshot: LiqiOperationSnapshot? = nil,
                        sequence: UInt64? = nil) -> String {
        WebSession.recommendationScript(show: show, recommendations: recs, tehaiTiles: tehai,
                                        tsumoTile: tsumo, snapshot: snapshot,
                                        recommendationsOplistSequence: sequence)
    }

    private func context(_ script: String) throws -> [String: Any] {
        let line = try XCTUnwrap(script.split(separator: "\n").first {
            $0.hasPrefix("window.__nakiRecommendationContext = ")
        })
        let json = line.dropFirst("window.__nakiRecommendationContext = ".count).dropLast()
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    func testRecommendationsJSONSurvivesNonFiniteProbability() throws {
        let recs = [Recommendation(tile: "1m", probability: .nan, actionType: .discard),
                    Recommendation(tile: "2m", probability: .infinity, actionType: .discard)]
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(WebSession.recommendationsJSON(recs).utf8)) as? [[String: Any]])
        XCTAssertEqual(parsed.map { $0["probability"] as? Double }, [0, 0])
    }

    func testPublisherReadsOnlyCurrentInstalledPluginTargets() throws {
        let ctx = try XCTUnwrap(JSContext())
        ctx.evaluateScript("var window = this;")
        func published(_ body: String) throws -> [String] {
            let value = ctx.evaluateScript("(function(){\n\(body)\n})()")
            XCTAssertNil(ctx.exception)
            return try XCTUnwrap(value?.toArray() as? [String])
        }
        let riichi = script([rec(.riichi, "reach"), rec(.discard, "3p")])
        XCTAssertEqual(try published(riichi), [])
        ctx.evaluateScript("""
            var render = { installed: true, targetRevision: 4, targets: { "1p": [1,0,0] } };
            window.__nakiHighlight = { state: () => render };
            """)
        XCTAssertEqual(try published(riichi), [])
        ctx.evaluateScript("""
            window.__nakiPlugins = { recommendationsChanged: function(recs, context) {
                render.targetRevision++;
                render.targets = { "1p": [0.6,0.6,0.6,0.55] };
                const marks = recs[0].actionType === "riichi" ? [recs[1].tile] : context.callTiles;
                for (const tile of marks) render.targets[tile] = [0.5,1,0.5];
            }};
            """)
        XCTAssertEqual(try published(riichi), ["3p"])
        let chi = Recommendation(tile: "chi_0", probability: 1, actionType: .chi, consumed: ["4m", "5mr"])
        let meld = script([chi], snapshot: snapshot([.chi], combination: ["4m|0m"]), sequence: 7)
        XCTAssertEqual(try published(meld), ["4m", "5mr"])
        ctx.evaluateScript("render.installed = false;")
        XCTAssertEqual(try published(riichi), [])
        ctx.evaluateScript("render.installed = true; delete window.__nakiPlugins;")
        XCTAssertEqual(try published(meld), [])
    }

    func testOffPublishesNothingAndClears() throws {
        let out = script(show: false, [rec(.pon)], tehai: ["1m"], tsumo: "2m",
                         snapshot: snapshot([.pon], combination: ["3m|3m"]), sequence: 7)
        XCTAssertTrue(out.contains("window.__nakiRecommendations = [];"))
        XCTAssertTrue(out.hasSuffix(GameHighlightScript.clear))
        let ctx = try context(out)
        XCTAssertEqual(ctx["hand"] as? [String], [])
        XCTAssertEqual(ctx["callTiles"] as? [String], [])
    }

    func testShownPublishesRecommendationsAndHandWithDrawnTile() throws {
        let out = script([rec(.discard, "5m")], tehai: ["1m", "5m"], tsumo: "9p")
        XCTAssertFalse(out.contains("window.__nakiRecommendations = [];"))
        XCTAssertFalse(out.hasSuffix(GameHighlightScript.clear))
        XCTAssertEqual(try context(out)["hand"] as? [String], ["1m", "5m", "9p"])
    }

    func testPonPublishesCombinationAndCallOpportunity() throws {
        let ctx = try context(script([rec(.pon)], snapshot: snapshot([.pon], combination: ["3m|3m"]), sequence: 7))
        XCTAssertEqual(ctx["callTiles"] as? [String], ["3m", "3m"])
        XCTAssertEqual(ctx["isCallOpportunity"] as? Bool, true)
    }

    func testHighlightUsesExactRedCombinationAndSelectedKanKind() throws {
        let chi = Recommendation(tile: "chi_0", probability: 1, actionType: .chi, consumed: ["5mr", "4m"])
        let op = snapshot([.chi], combination: ["4m|5m", "4m|0m"])
        let ctx = try context(script([chi], snapshot: op, sequence: 7))
        XCTAssertEqual(ctx["callTiles"] as? [String], ["4m", "5mr"])
        let kan = Recommendation(tile: "kan", probability: 1, actionType: .kan, kanKind: .kakan,
                                 consumed: ["5p", "5p", "5p"], meldTile: "5pr")
        let options = snapshot([.ankan, .kakan], combination: ["2p", "0p"])
        let selected = try context(script([kan], snapshot: options, sequence: 7))
        XCTAssertEqual(selected["callTiles"] as? [String], ["5pr"])
        for tiles in ["5p|5p|5p", "5p|5p|5p|0p"] {
            let group = snapshot([.kakan], combination: [tiles])
            XCTAssertEqual(try context(script([kan], snapshot: group, sequence: 7))["callTiles"] as? [String], ["5pr"])
        }
    }

    func testKanWithSeveralCombinationsPublishesNoCallTiles() throws {
        let ctx = try context(script([rec(.kan)], snapshot: snapshot([.minkan], combination: ["4m|4m|4m", "4m|4m|0m"]),
                                     sequence: 7))
        XCTAssertEqual(ctx["callTiles"] as? [String], [])
    }

    func testSnapshotFromAnotherOplistPublishesNoCall() throws {
        let ctx = try context(script([rec(.pon)], snapshot: snapshot([.pon], combination: ["3m|3m"]), sequence: 6))
        XCTAssertEqual(ctx["callTiles"] as? [String], [])
        XCTAssertEqual(ctx["isCallOpportunity"] as? Bool, false)
    }
}
