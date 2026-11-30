import QuartzCore
import SwiftUI

struct SettingsView: View {
    var onPrewarm: () -> Void

    @AppStorage(Keys.engine) private var engine: EngineMode = Defaults.engine
    @AppStorage(Keys.source) private var source: SourceLanguage = Defaults.source
    @AppStorage(Keys.backend) private var backend: LLMBackend = Defaults.backend
    @AppStorage(Keys.baseURL) private var baseURL: String = Defaults.baseURL
    @AppStorage(Keys.model) private var model: String = Defaults.model
    @AppStorage(Keys.systemPrompt) private var systemPrompt: String = Defaults.systemPrompt
    @AppStorage(Keys.glossary) private var glossary: String = ""
    @AppStorage(Keys.fontSize) private var fontSize: Double = Defaults.fontSize
    @AppStorage(Keys.showOriginal) private var showOriginal = true
    @AppStorage(Keys.liveAfterSelect) private var liveAfterSelect = true
    @AppStorage(Keys.centerTranslation) private var centerTranslation = true
    @AppStorage(Keys.captureWindow) private var captureWindow = true
    @AppStorage(Keys.subtitleLines) private var subtitleLines = 3
    @AppStorage(Keys.livePreview) private var livePreview = true

    @State private var testing = false
    @State private var testResult = ""

    var body: some View {
        Form {
            Section("翻譯") {
                Picker("引擎", selection: $engine) {
                    ForEach(EngineMode.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: engine) { _, _ in onPrewarm() }
                Picker("來源語言", selection: $source) {
                    ForEach(SourceLanguage.allCases) { Text($0.title).tag($0) }
                }
                LabeledContent("目標語言", value: "繁體中文（台灣）")
                Toggle("框選後持續即時翻譯（畫面文字改變就自動重翻）", isOn: $liveAfterSelect)
                Toggle("只擷取框選處的視窗（被其他視窗蓋住也能翻譯）", isOn: $captureWindow)
            }

            Section("本地 LLM") {
                Picker("後端", selection: $backend) {
                    ForEach(LLMBackend.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: backend) { _, newValue in baseURL = newValue.defaultURL }
                TextField("伺服器網址", text: $baseURL)
                TextField("模型名稱", text: $model)

                VStack(alignment: .leading, spacing: 4) {
                    Text("系統提示詞")
                    TextEditor(text: $systemPrompt)
                        .font(.system(size: 12))
                        .frame(height: 110)
                    Button("恢復預設提示詞") { systemPrompt = Defaults.systemPrompt }
                        .buttonStyle(.link)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("專有名詞對照（每行一組，例如：天海春香=天海春香）")
                    TextEditor(text: $glossary)
                        .font(.system(size: 12))
                        .frame(height: 70)
                }

                HStack(alignment: .firstTextBaseline) {
                    Button(testing ? "測試中…" : "測試並預熱模型") { test() }
                        .disabled(testing)
                    Text(testResult)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(4)
                }
                Text("第一次測試包含載入模型的時間，再按一次才是實際翻譯速度。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("聽譯（聲音翻譯）") {
                Stepper("字幕條顯示最近 \(subtitleLines) 句", value: $subtitleLines, in: 1...8)
                Toggle("邊講邊翻（辨識中就先顯示暫定譯文）", isOn: $livePreview)
                Text("從選單列的「聲音來源」選擇要聽的 App（例如「音樂」播放的廣播劇 CD），只會擷取那個 App 的聲音。辨識語言跟著「來源語言」設定，自動偵測時用日文。每句講完後會再單獨辨識一次（比較準），字幕才換成正式版本。用 LLM 翻譯時會提示模型「這是語音辨識結果、可能有同音字錯誤」，讓它依上下文修正。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("顯示") {
                Stepper("字級：\(Int(fontSize))", value: $fontSize, in: 11...32)
                Toggle("顯示原文", isOn: $showOriginal)
                Toggle("文字置中（原文與譯文）", isOn: $centerTranslation)
            }

            Section("快捷鍵") {
                LabeledContent("框選翻譯", value: "⌥⇧T")
                LabeledContent("翻譯上次區域（即時模式中：強制重新辨識）", value: "⌥⇧R")
                LabeledContent("開始／停止即時翻譯", value: "⌥⇧L")
                LabeledContent("開始／停止聽譯（聲音翻譯）", value: "⌥⇧A")
                LabeledContent("關閉結果視窗（同時停止即時翻譯）", value: "Esc（先點一下視窗）")
                LabeledContent("調整結果視窗寬度", value: "拖曳左右邊緣（雙擊恢復自動）")
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 680)
    }

    private func test() {
        testing = true
        testResult = ""
        let cfg = AppSettings.shared.llmConfig
        Task {
            let start = CACurrentMediaTime()
            do {
                let r = try await LLMTranslator.translate(
                    text: "こんにちは、プロデューサーさん！今日もよろしくお願いします。",
                    config: cfg
                ) { _ in }
                let ms = Int((CACurrentMediaTime() - start) * 1000)
                testResult = "\(r)（\(ms) ms）"
            } catch {
                testResult = "失敗：\(error.localizedDescription)"
            }
            testing = false
        }
    }
}
