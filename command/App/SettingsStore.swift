//
//  SettingsStore.swift
//  Naki
//
//  使用者設定的單一持有者（`NakiEnvironment.settings`）。
//
//  持久化 key、設定值與「這條 path 支不支援自動送出」的能力旗標都住在這裡：
//  View 問「選單上要不要有『自動』」不必認得頁面 service，key 字串也只有一份定義。
//

import Foundation
import SwiftUI

/// 雀魂的區服。
///
/// **三個服跑同一份 client**：2026-08-09 實測三個 `version.json` 完全相同
/// （`0.11.252.w`），所以 Liqi 協定一致——Naki 不需要為不同服準備不同的 parser，
/// 也不需要在 UI 上把非國服標成「未驗證」。這個結論會隨雀魂改版失效，
/// 換服之後解析大量失敗的話，先回頭比對這三個 `version.json`。
///
/// URL 是**唯一定義點**：`WebSession.loadMajsoul` 與選擇畫面都讀這裡，
/// 不要在別處再寫一次字面值（先前那份寫死在 `WebSession.swift` 的 URL 就是這樣長出來的）。
enum MajsoulServer: String, CaseIterable, Identifiable, Sendable {
    case cn
    case jp
    case intl

    nonisolated var id: String { rawValue }

    /// 各服自己的招牌，不是翻譯——選單上要能對應到使用者實際看到的畫面。
    nonisolated var displayName: String {
        switch self {
        case .cn:   return "雀魂麻將"
        case .jp:   return "じゃんたま"
        case .intl: return "MahjongSoul"
        }
    }

    nonisolated var displayNameKey: LocalizedStringKey { LocalizedStringKey(displayName) }

    /// 繁中 key；SwiftUI 用 `regionNameKey`，拼進 String 用 `localizedRegionName`。
    nonisolated var regionName: String {
        switch self {
        case .cn:   return "國服"
        case .jp:   return "日服"
        case .intl: return "國際服"
        }
    }

    nonisolated var regionNameKey: LocalizedStringKey { LocalizedStringKey(regionName) }
    nonisolated var localizedRegionName: String { L10n.text(.init(regionName)) }

    nonisolated var urlString: String {
        switch self {
        case .cn:   return "https://game.maj-soul.com/1/"
        case .jp:   return "https://game.mahjongsoul.com/"
        case .intl: return "https://mahjongsoul.game.yo-star.com/"
        }
    }

    nonisolated var url: URL? { URL(string: urlString) }

    /// 選單第二行顯示的網域（讓人看得出自己要連去哪，尤其國服與國際服長得不像）
    nonisolated var host: String { URL(string: urlString)?.host ?? urlString }
}

/// 使用者設定與「這條 WebView 路徑能做什麼」的唯一持有者。
///
/// 邊界：
/// - 自動打牌**模式**不在這裡。它的持久化權威是 `AutoPlayModeStore`、收斂權威是
///   `AutoPlayAvailability.commit`，而「現在生效的是哪一個」住在 `GameStore`。
///   這裡只放「這條 path 允不允許 `.auto` 這個選項」。
/// - 牌局資料不在這裡（`GameStore`）。
@Observable
@MainActor
final class SettingsStore {

    /// test host 就是 App 本體，`NakiRuntime()` 在任何 `setUp` 之前就建構。
    nonisolated static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    /// 預設落點的唯一出入口（inline 初值（`init()` 路徑）、`defaults`、`AutoPlayModeStore.defaults`、`L10n.defaults`、
    /// `ObservedMatchSids.shared`、ContentView 的 `@AppStorage`、所有 `load…(from:)`／`save…(to:)` 的預設參數）。
    /// Foundation 允許多執行緒共用同一個 UserDefaults。只豁免這個固定參照，
    /// 不替任意 UserDefaults 子類別宣告 Sendable，也不改變各個測試 host 的儲存位置。
    nonisolated(unsafe) static let standard = resolveDefaults(environment: ProcessInfo.processInfo.environment)

    private nonisolated static let uiTestSuite = "naki.tests.ui"

    /// suite 名稱無效（`UserDefaults(suiteName:)` 回 nil）時退回 `uiTestSuite`，不退回真實設定檔。
    nonisolated static func resolveDefaults(environment: [String: String]) -> UserDefaults {
        guard let name = resolveSuiteName(environment: environment) else { return .standard }
        return UserDefaults(suiteName: name) ?? UserDefaults(suiteName: uiTestSuite)!
    }

    /// nil＝真實設定檔。test host 落 `naki.tests.host`；Debug 下 UI 測試以 `NAKI_UI_TEST_DEFAULTS_SUITE` 指定 suite，
    /// key 一出現就不落真實設定檔（不以 `naki.tests.` 開頭，含空字串，一律退回 `uiTestSuite`）。Release 忽略該 key。
    nonisolated static func resolveSuiteName(environment: [String: String]) -> String? {
        if environment["XCTestConfigurationFilePath"] != nil {
            #if DEBUG
            if let id = environment["NAKI_TEST_RUN_ID"].flatMap(UUID.init(uuidString:)) {
                return "naki.tests.host." + id.uuidString
            }
            #endif
            return "naki.tests.host"
        }
        #if DEBUG
        if let suite = environment["NAKI_UI_TEST_DEFAULTS_SUITE"] { return suite.hasPrefix("naki.tests.") ? suite : uiTestSuite }
        #endif
        return nil
    }

    /// 所有寫入與 plugin 設定讀取的落點；正式碼是 `standard`，測試用 `init(defaults:)` 換成獨立 suite。
    @ObservationIgnored private var defaults = SettingsStore.standard

    var localModels = LocalModelChoice.load(from: SettingsStore.standard) {
        didSet { localModels.save(to: defaults) }
    }

    /// App 內語言的持久化 key。
    nonisolated static let appLanguageKey = "naki.appLanguage"

    nonisolated static func loadAppLanguage(from defaults: UserDefaults = SettingsStore.standard) -> AppLanguage {
        defaults.string(forKey: appLanguageKey).flatMap(AppLanguage.init(rawValue:)) ?? .system
    }

    nonisolated static func saveAppLanguage(_ language: AppLanguage, to defaults: UserDefaults = SettingsStore.standard) {
        defaults.set(language.rawValue, forKey: appLanguageKey)
    }

    /// 使用者選的語言；`.system` 跟隨系統。`.appLocale()` 與 `L10n` 都從這裡（或同一個 key）取 locale。
    var appLanguage: AppLanguage = SettingsStore.loadAppLanguage()
    {
        didSet {
            guard appLanguage != oldValue else { return }
            Self.saveAppLanguage(appLanguage, to: defaults)
        }
    }

    /// 覆寫 SwiftUI 的 locale；`nil` 表示不覆寫（沿用系統）。
    /// iOS 沒有 App 內語言選單（走「設定 → Naki → 語言」），一律不覆寫。
    var locale: Locale? {
        #if os(macOS)
        appLanguage.locale
        #else
        nil
        #endif
    }

    /// 背景保活的持久化 key。
    nonisolated static let keepAliveInBackgroundKey = "naki.keepAliveInBackground"

    /// 預設開：未設定過的 key 視為 true（`UserDefaults.bool` 會回 false，所以不能直接用）。
    nonisolated static func loadKeepAliveInBackground(
        from defaults: UserDefaults = SettingsStore.standard) -> Bool {
        defaults.object(forKey: keepAliveInBackgroundKey) as? Bool ?? true
    }

    /// 視窗在背景時讓遊戲主迴圈以低頻率繼續跑，否則 WebKit 停掉 rAF、Unity 不送心跳而斷線
    /// （實作見 `naki-core.js` 的 `__nakiKeepAlive`）。寫入即持久化。
    var keepAliveInBackground: Bool = SettingsStore.loadKeepAliveInBackground() {
        didSet {
            guard keepAliveInBackground != oldValue else { return }
            defaults.set(keepAliveInBackground, forKey: Self.keepAliveInBackgroundKey)
        }
    }

    // MARK: - 更新提醒

    nonisolated static let autoCheckUpdateKey = "naki.autoCheckUpdate"
    nonisolated static let lastUpdateCheckKey = "naki.lastUpdateCheck"
    nonisolated static let skippedUpdateVersionKey = "naki.skippedUpdateVersion"

    /// 預設開：未設定過的 key 視為 true。
    nonisolated static func loadAutoCheckUpdate(from defaults: UserDefaults = SettingsStore.standard) -> Bool {
        defaults.object(forKey: autoCheckUpdateKey) as? Bool ?? true
    }

    /// 啟動時自動檢查有沒有新版（只提示，不下載）。
    var autoCheckUpdate: Bool = SettingsStore.loadAutoCheckUpdate() {
        didSet {
            guard autoCheckUpdate != oldValue else { return }
            defaults.set(autoCheckUpdate, forKey: Self.autoCheckUpdateKey)
        }
    }

    nonisolated static func loadLastUpdateCheck(from defaults: UserDefaults = SettingsStore.standard) -> Date? {
        defaults.object(forKey: lastUpdateCheckKey) as? Date
    }

    nonisolated static func loadSkippedUpdateVersion(from defaults: UserDefaults = SettingsStore.standard) -> String? {
        defaults.string(forKey: skippedUpdateVersionKey)
    }

    /// 上次成功取得回應的時間（離線失敗不算，才不會吃掉 24 小時視窗）。
    var lastUpdateCheck: Date? = SettingsStore.loadLastUpdateCheck() {
        didSet { defaults.set(lastUpdateCheck, forKey: Self.lastUpdateCheckKey) }
    }

    /// 使用者按「略過此版本」的版號；自動檢查遇到同一版不再提示。
    var skippedUpdateVersion: String? = SettingsStore.loadSkippedUpdateVersion() {
        didSet { defaults.set(skippedUpdateVersion, forKey: Self.skippedUpdateVersionKey) }
    }

    // MARK: - 已啟用的插件

    nonisolated static let enabledPluginIdsKey = "naki.plugins.enabledIds"

    nonisolated static func loadEnabledPluginIds(from defaults: UserDefaults = SettingsStore.standard) -> Set<String> {
        Set(defaults.stringArray(forKey: enabledPluginIdsKey) ?? [])
    }

    /// 已啟用插件的 id 集合。**預設空集合——所有插件預設關閉**（§6.4）。
    /// 一般插件**立即生效**，帶送出守衛的插件啟用需重載：`NakiRuntime.setPluginEnabled` 走熱插拔（`hotApplyPlugin` 呼叫 enable/disable JS，不必重載頁面）；
    /// 頁面重載時，第二個 WKUserScript 在 document start 依這個集合注入。
    var enabledPluginIds: Set<String> = SettingsStore.loadEnabledPluginIds() {
        didSet {
            guard enabledPluginIds != oldValue else { return }
            defaults.set(Array(enabledPluginIds).sorted(),
                         forKey: Self.enabledPluginIdsKey)
        }
    }

    nonisolated static let pluginsMayModifyOutboundKey = "naki.plugins.mayModifyOutbound"

    nonisolated static func loadPluginsMayModifyOutbound(from defaults: UserDefaults = SettingsStore.standard) -> Bool {
        defaults.bool(forKey: pluginsMayModifyOutboundKey)
    }

    /// L3 總開關（§8.1）：插件能不能送出／改寫 Liqi request（用你的帳號送遊戲動作）。
    /// **預設 false**——即使插件有 injectSend capability（規格中的 rewriteSend 尚未實作），總開關關著就一律拒絕。
    /// 這對應 CLAUDE.md「送 Liqi request 前先確認」；開啟前 UI 要一次性確認。
    var pluginsMayModifyOutbound: Bool = SettingsStore.loadPluginsMayModifyOutbound() {
        didSet {
            guard pluginsMayModifyOutbound != oldValue else { return }
            defaults.set(pluginsMayModifyOutbound, forKey: Self.pluginsMayModifyOutboundKey)
        }
    }

    /// 插件設定值（§7.10a）。key = `plugin.<id>.<key>`，值只有 String/Double/Bool。
    /// 分開存（不進 `enabledPluginIds`），命名空間隔離避免插件之間互撞。
    nonisolated static func pluginSettingKey(_ pluginId: String, _ key: String) -> String {
        "plugin.\(pluginId).\(key)"
    }

    /// 讀某插件在給定 keys 上的使用者覆寫（沒設過的 key 不出現 → 呼叫端回退 default）。
    func pluginSettingOverrides(pluginId: String, keys: [String]) -> [String: Any] {
        var out: [String: Any] = [:]
        for key in keys {
            if let v = defaults.object(forKey: Self.pluginSettingKey(pluginId, key)) {
                out[key] = v
            }
        }
        return out
    }

    func pluginSettingValue(pluginId: String, key: String) -> Any? {
        defaults.object(forKey: Self.pluginSettingKey(pluginId, key))
    }

    func setPluginSettingValue(pluginId: String, key: String, value: Any) {
        defaults.set(value, forKey: Self.pluginSettingKey(pluginId, key))
    }

    // MARK: - 雀魂區服

    nonisolated static let majsoulServerKey = "MajsoulServer"
    nonisolated static let pinMajsoulServerKey = "PinMajsoulServer"

    nonisolated static func loadMajsoulServer(from defaults: UserDefaults = SettingsStore.standard) -> MajsoulServer {
        MajsoulServer(rawValue: defaults.string(forKey: majsoulServerKey) ?? "") ?? .cn
    }

    /// 要連哪個區服。預設國服＝這個功能出現之前的寫死行為，升級不會換掉任何人的服。
    ///
    /// 存 `rawValue` 而不是 index：日後在中間插一個新區服，index 會讓所有人默默換服。
    var majsoulServer: MajsoulServer = SettingsStore.loadMajsoulServer() {
        didSet {
            guard majsoulServer != oldValue else { return }
            defaults.set(majsoulServer.rawValue, forKey: Self.majsoulServerKey)
        }
    }

    nonisolated static let majsoulUserAgentKey = "MajsoulUserAgent"
    nonisolated static let majsoulExtraHeadersKey = "MajsoulExtraHeaders"

    nonisolated static func loadExtraHeaders(from defaults: UserDefaults = SettingsStore.standard) -> [String: String] {
        defaults.dictionary(forKey: majsoulExtraHeadersKey) as? [String: String] ?? [:]
    }

    nonisolated static func saveExtraHeaders(_ headers: [String: String], to defaults: UserDefaults = SettingsStore.standard) {
        defaults.set(headers, forKey: majsoulExtraHeadersKey)
    }

    nonisolated static func loadMajsoulUserAgent(from defaults: UserDefaults = SettingsStore.standard) -> String {
        defaults.string(forKey: majsoulUserAgentKey) ?? ""
    }

    /// 載入雀魂時的 User-Agent；空字串＝用 WebKit 預設。套用到全部請求（含 WebSocket 握手）。
    var majsoulUserAgent: String = SettingsStore.loadMajsoulUserAgent() {
        didSet {
            guard majsoulUserAgent != oldValue else { return }
            defaults.set(majsoulUserAgent, forKey: Self.majsoulUserAgentKey)
        }
    }

    /// 額外的請求 header（名稱大小寫原樣保留）。只作用於頁面主文件請求。
    var majsoulExtraHeaders: [String: String] = SettingsStore.loadExtraHeaders()
    {
        didSet {
            guard majsoulExtraHeaders != oldValue else { return }
            Self.saveExtraHeaders(majsoulExtraHeaders, to: defaults)
        }
    }

    nonisolated static func loadPinMajsoulServer(from defaults: UserDefaults = SettingsStore.standard) -> Bool {
        defaults.bool(forKey: pinMajsoulServerKey)
    }

    /// 啟動時是否**跳過**詢問，直接用 `majsoulServer`。
    ///
    /// 預設 false＝每次啟動都問。選擇畫面上那個「以後都用這個」勾選就是寫這個值，
    /// 設定頁可以隨時取消（取消之後下次啟動又會問）。
    ///
    /// 預設值剛好等於 `UserDefaults.bool` 對未設定 key 的回傳（false），所以不必
    /// `register(defaults:)`——與 `showStatusBar` 同一個理由，哪天要改預設就得補註冊。
    var pinMajsoulServer: Bool = SettingsStore.loadPinMajsoulServer() {
        didSet {
            guard pinMajsoulServer != oldValue else { return }
            defaults.set(pinMajsoulServer, forKey: Self.pinMajsoulServerKey)
        }
    }

    /// 狀態訊息浮層的持久化 key。
    nonisolated static let showStatusBarKey = "ShowStatusBar"

    nonisolated static func loadShowStatusBar(from defaults: UserDefaults = SettingsStore.standard) -> Bool {
        defaults.bool(forKey: showStatusBarKey)
    }

    /// 牌桌底部那條狀態訊息浮層要不要顯示（**只有 iOS 讀**）。
    ///
    /// 預設關閉：它疊在牌桌上，而內容多半是「已連線到雀魂伺服器」這種一次性回饋，
    /// 或 `skip:noOplist` 這種診斷輸出——兩者都不值得長期佔著手牌上方那條。要看的人
    /// 自己開，真正不會自己好的錯誤走橫幅（`JSInjectionFailureBanner` 那一組），
    /// 不受這個開關影響。
    ///
    /// **預設值剛好等於 `UserDefaults.bool` 對未設定 key 的回傳值（false）**，所以不必
    /// `register(defaults:)`。哪天要把預設改成 true，就得補註冊——沒補的話新裝的人會
    /// 拿到 false，而程式碼上看起來是 true。
    ///
    /// macOS 不讀它：那邊的狀態列是 `safeAreaInset` 排版的一列，不疊在任何東西上，
    /// 沒有這個開關要解決的問題。
    var showStatusBar: Bool = SettingsStore.loadShowStatusBar() {
        didSet {
            guard showStatusBar != oldValue else { return }
            defaults.set(showStatusBar, forKey: Self.showStatusBarKey)
        }
    }

    // MARK: - 自動打牌基準延遲

    /// 延遲 stepper 的持久化 key。
    ///
    /// 它不取代 `ActionDelayModel` 的隨機分布（那是防偵測的刻意設計），而是當它的
    /// **縮放係數**：stepper 的秒數乘在整個抽樣值上，1.0s 等於現行行為。
    /// 讀取端是 `AutoPlayEngine`（經 `Context.actionDelayScale`）→ `ActionDelayModel.delay(for:scale:)`。
    ///
    /// 持久化機制與 mode 同一套（單一 UserDefaults key、重啟還原）；差別是它沒有需要
    /// 一次性遷移的舊 key，所以直接住在 `SettingsStore` 而不必像 `AutoPlayModeStore` 另立型別。
    nonisolated static let actionDelaySecondsKey = "naki.actionDelaySeconds"

    /// stepper 範圍與步進（UI 與 clamp 共用同一份定義）。
    ///
    /// 1.0s＝現行行為；向下更快、向上更慢。
    nonisolated static let actionDelayRange: ClosedRange<Double> = 0.5...3.0
    nonisolated static let actionDelayStep: Double = 0.1
    nonisolated static let defaultActionDelaySeconds: Double = 1.0

    /// 把任意輸入夾回合法區間（防止舊版或外部寫入落在範圍外）。
    nonisolated static func clampActionDelay(_ value: Double) -> Double {
        min(max(value, actionDelayRange.lowerBound), actionDelayRange.upperBound)
    }

    /// 讀取持久化的基準秒數（沒有存檔回預設 1.0s；越界值夾回區間）。
    nonisolated static func loadActionDelaySeconds(_ defaults: UserDefaults = SettingsStore.standard) -> Double {
        guard defaults.object(forKey: actionDelaySecondsKey) != nil else {
            return defaultActionDelaySeconds
        }
        return clampActionDelay(defaults.double(forKey: actionDelaySecondsKey))
    }

    /// 寫入基準秒數（寫入即夾回區間，永不持久化越界值）。
    nonisolated static func saveActionDelaySeconds(_ value: Double,
                                                   to defaults: UserDefaults = SettingsStore.standard) {
        defaults.set(clampActionDelay(value), forKey: actionDelaySecondsKey)
    }

    /// 使用者設定的自動打牌基準延遲（秒）。UI 顯示成 `1.0s`。
    ///
    /// 寫入即持久化：stepper 的 Binding 直接讀寫這一份，`AutoPlayEngine` 每一輪
    /// 從 `actionDelayScale` 讀新值——少了這個讀取端，stepper 就只是個假控制。
    var actionDelaySeconds: Double = SettingsStore.loadActionDelaySeconds() {
        didSet {
            let clamped = Self.clampActionDelay(actionDelaySeconds)
            if clamped != actionDelaySeconds {
                actionDelaySeconds = clamped   // 二次進 didSet：clamped==self → 下面 guard 擋住
                return
            }
            guard actionDelaySeconds != oldValue else { return }
            Self.saveActionDelaySeconds(actionDelaySeconds, to: defaults)
        }
    }

    /// 基準秒數 → `ActionDelayModel.delay(for:scale:)` 的縮放係數。
    ///
    /// 語意是「基準秒數 / 1.0」——基準預設 1.0s，所以係數就等於秒數；除法留著是為了
    /// 讓「1.0s＝現行行為（scale 1.0）」寫在型別上，而不是靠 reader 記得預設值剛好是 1。
    /// 抽成 `nonisolated static` 是為了不必建立實例（更不必碰 `.standard`）就能單測這條換算。
    nonisolated static func actionDelayScale(forSeconds seconds: Double) -> Double {
        seconds / defaultActionDelaySeconds
    }

    /// 給 `AutoPlayEngine.Context.actionDelayScale` 讀的縮放係數。
    var actionDelayScale: Double {
        Self.actionDelayScale(forSeconds: actionDelaySeconds)
    }

    // MARK: - 全自動：三麻還是四麻

    /// 「全自動」續局要排哪一種的持久化 key。
    nonisolated static let fullAutoPrefersSanmaKey = "naki.fullAutoPrefersSanma"

    /// 預設四麻。
    ///
    /// 不是隨手挑的預設：bundled Core ML 是四麻模型，三麻靠本地 Akagi 三麻（default strength）
    /// 或雲端 3p。預設放在行為最熟悉、有 Mortal 強度的那一邊。
    nonisolated static func loadFullAutoPrefersSanma(
        from defaults: UserDefaults = SettingsStore.standard) -> Bool {
        defaults.bool(forKey: fullAutoPrefersSanmaKey)
    }

    /// 全自動續局排三麻（true）還是四麻（false）。寫入即持久化。
    ///
    /// 讀取端是 `AutoRematchEngine.Context.prefersSanma`；它只影響**續局排哪一種**，
    /// 不影響進行中的對局（那由伺服器發的 `start_game.is3P` 決定）。
    var fullAutoPrefersSanma: Bool = SettingsStore.loadFullAutoPrefersSanma() {
        didSet {
            guard fullAutoPrefersSanma != oldValue else { return }
            defaults.set(fullAutoPrefersSanma,
                         forKey: Self.fullAutoPrefersSanmaKey)
        }
    }

    /// 續局在段位允許的房間裡挑最低還是最高的持久化 key。
    nonisolated static let fullAutoRoomPreferenceKey = "naki.fullAutoRoomPreference"

    /// 預設挑**最低**的房間。
    ///
    /// 段位場輸了會掉分，掉到門檻以下就退房。挑最低＝對手最弱、掉段風險最小，
    /// 是「放著讓它一直打」這個情境下唯一不會愈打愈糟的預設。
    nonisolated static func loadFullAutoRoomPreference(
        from defaults: UserDefaults = SettingsStore.standard) -> RoomPreference {
        (defaults.string(forKey: fullAutoRoomPreferenceKey))
            .flatMap(RoomPreference.init(rawValue:)) ?? .lowest
    }

    /// 續局挑房偏好。寫入即持久化。
    var fullAutoRoomPreference: RoomPreference = SettingsStore.loadFullAutoRoomPreference() {
        didSet {
            guard fullAutoRoomPreference != oldValue else { return }
            defaults.set(fullAutoRoomPreference.rawValue,
                         forKey: Self.fullAutoRoomPreferenceKey)
        }
    }

    // MARK: - 雲端推論（docs/archive/plan/cloud-inference-plan.md）

    /// 三個非機密欄位走 UserDefaults（與本檔既有 pattern 同款）；
    /// **API key 走 Keychain**（`CloudKeyStore`）——credential 不落入
    /// 可能被 bug report 附上的 plist。
    nonisolated static let cloudEnabledKey = "naki.cloud.enabled"
    nonisolated static let cloudBaseURLKey = "naki.cloud.baseURL"
    nonisolated static let cloudModel4PKey = "naki.cloud.model4p"
    nonisolated static let cloudModel3PKey = "naki.cloud.model3p"

    /// 預設伺服器（Akagi 官方；與其 `DEFAULT_API_BASE_URL` 一致）。
    /// 預填省得使用者打字；沒貼 key 之前 `isActive` 恆為 false，不會連線。
    nonisolated static let defaultCloudBaseURL = "https://mjapi.shinkuan.me"

    nonisolated static func loadCloudInferenceEnabled(from defaults: UserDefaults = SettingsStore.standard) -> Bool {
        defaults.bool(forKey: cloudEnabledKey)
    }

    nonisolated static func loadCloudServerURL(from defaults: UserDefaults = SettingsStore.standard) -> String {
        defaults.string(forKey: cloudBaseURLKey) ?? defaultCloudBaseURL
    }

    nonisolated static func loadCloudModel4P(from defaults: UserDefaults = SettingsStore.standard) -> String {
        defaults.string(forKey: cloudModel4PKey) ?? ""
    }

    nonisolated static func loadCloudModel3P(from defaults: UserDefaults = SettingsStore.standard) -> String {
        defaults.string(forKey: cloudModel3PKey) ?? ""
    }

    /// 設定頁用此版本區分探測結果，金鑰及其片段都不進 SwiftUI 的 task id。
    private(set) var cloudProbeRevision: UInt64 = 0

    /// 啟用雲端推論。開著但 URL/key 缺任一 ⇒ 實際仍是本地（`CloudInferenceConfig.isActive`）。
    var cloudInferenceEnabled: Bool = SettingsStore.loadCloudInferenceEnabled() {
        didSet {
            guard cloudInferenceEnabled != oldValue else { return }
            cloudProbeRevision &+= 1
            defaults.set(cloudInferenceEnabled, forKey: Self.cloudEnabledKey)
        }
    }

    /// 推論伺服器 base URL。
    var cloudServerURL: String = SettingsStore.loadCloudServerURL() {
        didSet {
            guard cloudServerURL != oldValue else { return }
            cloudProbeRevision &+= 1
            defaults.set(cloudServerURL, forKey: Self.cloudBaseURLKey)
        }
    }

    /// Bearer API key。讀寫都在 Keychain；這份只是 UI 綁定用的記憶體鏡像。
    // A fresh code signature may require macOS consent. Local-only startup
    // and the AI model picker must never try to unlock a cloud credential.
    @ObservationIgnored private var readCloudKey: () -> String = { CloudKeyStore.load() }
    @ObservationIgnored private lazy var cachedCloudKey = readCloudKey()

    var cloudAPIKey: String {
        get {
            _ = cloudProbeRevision
            return cachedCloudKey
        }
        set {
            guard newValue != cachedCloudKey else { return }
            cachedCloudKey = newValue
            cloudProbeRevision &+= 1
            CloudKeyStore.save(newValue)
        }
    }

    /// 四麻模型 id；空字串 ⇒ 伺服器預設。
    var cloudModel4P: String = SettingsStore.loadCloudModel4P() {
        didSet {
            guard cloudModel4P != oldValue else { return }
            defaults.set(cloudModel4P, forKey: Self.cloudModel4PKey)
        }
    }

    /// 三麻模型 id；空字串 ⇒ 伺服器預設。
    /// 雲端優先、本地接手：三麻局雲端失敗或未啟用時，由本地 `AkagiSanmaBot`（Akagi v3 三麻，
    /// 非 Mortal 等級）決策，`decisionSource` 如實顯示來源。
    var cloudModel3P: String = SettingsStore.loadCloudModel3P() {
        didSet {
            guard cloudModel3P != oldValue else { return }
            defaults.set(cloudModel3P, forKey: Self.cloudModel3PKey)
        }
    }

    /// 給 `NativeBotController.cloudConfigProvider` 的值快照（每決策點重讀）。
    var cloudConfig: CloudInferenceConfig {
        CloudInferenceConfig(enabled: cloudInferenceEnabled,
                             baseURL: cloudServerURL,
                             apiKey: cloudInferenceEnabled ? cloudAPIKey : "",
                             model4P: cloudModel4P,
                             model3P: cloudModel3P)
    }

    /// 目前這條 WebView 路徑是否提供自動送出。
    ///
    /// 不是使用者設定，而是「設定選單上有沒有這個選項」的依據：
    /// WebPage path（macOS/iOS 26+）是 true；Legacy path（iOS 17–25 的 WKWebView）是 false
    /// ——那條路缺輪詢閘門與重試保護，而且沒有任何實機對局驗證（見 `AutoPlayAvailability`）。
    ///
    /// **只由 `NakiRuntime` 在建立 `WebSession` 之後寫入一次**（能力由 backend 決定，
    /// 而 backend 要先有 settings 才能建；順序上必須是兩步）。
    private(set) var supportsAutoPlay = true

    /// `nonisolated`：`NakiEnvironment` 的 Preview 預設值要在 `@Entry` 生成的
    /// **nonisolated** `EnvironmentKey.defaultValue` 裡建起來。
    nonisolated init() {}

    /// 測試注入縫：整份設定（初值與之後的每次寫入）都走傳入的 `defaults`。
    ///
    /// 與 `nonisolated init()` 並存的原因：nonisolated init 不能對 `@MainActor` 的 stored property
    /// 賦值，所以 `init()` 必須靠 inline 初值（讀 `standard`）；這個 init 在 MainActor 上，
    /// 以傳入的 suite 重讀一遍覆蓋。直接寫 `@Observable` 的備份欄位（`_name`）：經由屬性賦值會觸發
    /// `didSet`，把「與 `standard` 讀到的初值不同」的值回寫進 suite。
    init(defaults: UserDefaults, readCloudKey: @escaping () -> String = { CloudKeyStore.load() }) {
        self.defaults = defaults
        self.readCloudKey = readCloudKey
        _localModels = LocalModelChoice.load(from: defaults)
        _appLanguage = Self.loadAppLanguage(from: defaults)
        _keepAliveInBackground = Self.loadKeepAliveInBackground(from: defaults)
        _autoCheckUpdate = Self.loadAutoCheckUpdate(from: defaults)
        _lastUpdateCheck = Self.loadLastUpdateCheck(from: defaults)
        _skippedUpdateVersion = Self.loadSkippedUpdateVersion(from: defaults)
        _enabledPluginIds = Self.loadEnabledPluginIds(from: defaults)
        _pluginsMayModifyOutbound = Self.loadPluginsMayModifyOutbound(from: defaults)
        _majsoulServer = Self.loadMajsoulServer(from: defaults)
        _majsoulUserAgent = Self.loadMajsoulUserAgent(from: defaults)
        _majsoulExtraHeaders = Self.loadExtraHeaders(from: defaults)
        _pinMajsoulServer = Self.loadPinMajsoulServer(from: defaults)
        _showStatusBar = Self.loadShowStatusBar(from: defaults)
        _actionDelaySeconds = Self.loadActionDelaySeconds(defaults)
        _fullAutoPrefersSanma = Self.loadFullAutoPrefersSanma(from: defaults)
        _fullAutoRoomPreference = Self.loadFullAutoRoomPreference(from: defaults)
        _cloudInferenceEnabled = Self.loadCloudInferenceEnabled(from: defaults)
        _cloudServerURL = Self.loadCloudServerURL(from: defaults)
        _cloudModel4P = Self.loadCloudModel4P(from: defaults)
        _cloudModel3P = Self.loadCloudModel3P(from: defaults)
    }

    /// `@MainActor` class 在 NakiTests host 釋放會 SIGABRT（見 CLAUDE.md「專案結構的坑」）
    nonisolated deinit {}

    /// 由 `NakiRuntime` 在選定 WebView backend 之後告知這條 path 的能力
    func adoptAutoPlaySupport(_ supported: Bool) {
        supportsAutoPlay = supported
    }
}
