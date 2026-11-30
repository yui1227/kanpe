import Foundation
import CoreGraphics

// MARK: - 選項

enum EngineMode: String, CaseIterable, Identifiable {
    case apple, llm, hybrid
    var id: String { rawValue }
    var title: String {
        switch self {
        case .apple:  return "Apple 翻譯（最快）"
        case .llm:    return "本地 LLM"
        case .hybrid: return "兩段式（Apple 先出，LLM 再替換）"
        }
    }
}

enum LLMBackend: String, CaseIterable, Identifiable {
    case ollama, openAI
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ollama: return "Ollama"
        case .openAI: return "OpenAI 相容（LM Studio / mlx_lm.server）"
        }
    }
    var defaultURL: String {
        switch self {
        case .ollama: return "http://localhost:11434"
        case .openAI: return "http://localhost:1234"
        }
    }
}

enum SourceLanguage: String, CaseIterable, Identifiable {
    case auto, ja, en, ko, zhHans
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto:   return "自動偵測"
        case .ja:     return "日文"
        case .en:     return "英文"
        case .ko:     return "韓文"
        case .zhHans: return "簡體中文"
        }
    }
    /// Vision OCR 的辨識語言（順序代表優先度）
    var ocrLanguages: [String] {
        switch self {
        case .auto:   return ["ja-JP", "en-US"]
        case .ja:     return ["ja-JP", "en-US"]
        case .en:     return ["en-US"]
        case .ko:     return ["ko-KR", "en-US"]
        case .zhHans: return ["zh-Hans", "en-US"]
        }
    }
    /// 指定來源語言時直接用，不再偵測
    var localeLanguage: Locale.Language? {
        switch self {
        case .auto:   return nil
        case .ja:     return Locale.Language(identifier: "ja")
        case .en:     return Locale.Language(identifier: "en")
        case .ko:     return Locale.Language(identifier: "ko")
        case .zhHans: return Locale.Language(identifier: "zh-Hans")
        }
    }
}

// MARK: - UserDefaults keys / 預設值

enum Keys {
    static let engine = "engine"
    static let source = "sourceLanguage"
    static let backend = "llmBackend"
    static let baseURL = "llmBaseURL"
    static let model = "llmModel"
    static let systemPrompt = "llmSystemPrompt"
    static let glossary = "llmGlossary"
    static let fontSize = "fontSize"
    static let showOriginal = "showOriginal"
    static let liveAfterSelect = "liveAfterSelect"
    static let panelWidth = "panelWidth"
    static let centerTranslation = "centerTranslation"
    static let captureWindow = "captureWindow"
    static let audioSource = "audioSource"
    static let subtitleWidth = "subtitleWidth"
    static let subtitleLines = "subtitleLines"
    static let livePreview = "subtitleLivePreview"
}

enum Defaults {
    static let engine = EngineMode.apple
    static let source = SourceLanguage.auto
    static let backend = LLMBackend.ollama
    static let baseURL = LLMBackend.ollama.defaultURL
    static let model = "qwen2.5:3b"
    static let fontSize = 16.0
    static let systemPrompt = """
    你是專業的翻譯。請把使用者提供的文字翻譯成自然流暢的台灣繁體中文。
    規則：
    - 只輸出譯文，不要解釋、不要加引號、不要附上原文。
    - 保留原本的換行與段落。
    - 文字來自螢幕截圖的 OCR，可能有少量辨識錯誤，請依上下文推斷原意。
    - 人名與專有名詞若有對照表，依對照表翻譯。
    """
}

// MARK: - 讀取設定（給非 SwiftUI 的程式碼用）

/// UserDefaults 本身是執行緒安全的，這個類別沒有其他可變狀態
final class AppSettings: @unchecked Sendable {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    var engine: EngineMode {
        get { EngineMode(rawValue: d.string(forKey: Keys.engine) ?? "") ?? Defaults.engine }
        set { d.set(newValue.rawValue, forKey: Keys.engine) }
    }
    var source: SourceLanguage {
        get { SourceLanguage(rawValue: d.string(forKey: Keys.source) ?? "") ?? Defaults.source }
        set { d.set(newValue.rawValue, forKey: Keys.source) }
    }
    var backend: LLMBackend {
        LLMBackend(rawValue: d.string(forKey: Keys.backend) ?? "") ?? Defaults.backend
    }
    var baseURL: String {
        let s = (d.string(forKey: Keys.baseURL) ?? "").trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? backend.defaultURL : s
    }
    var model: String {
        let s = (d.string(forKey: Keys.model) ?? "").trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? Defaults.model : s
    }
    var systemPrompt: String {
        let s = d.string(forKey: Keys.systemPrompt) ?? ""
        return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Defaults.systemPrompt : s
    }
    var glossary: String { d.string(forKey: Keys.glossary) ?? "" }
    /// 使用者拖曳調整過的結果視窗寬度；nil 表示依框選範圍自動決定
    var panelWidth: CGFloat? {
        get {
            let w = d.double(forKey: Keys.panelWidth)
            return w > 0 ? CGFloat(w) : nil
        }
        set {
            if let newValue { d.set(Double(newValue), forKey: Keys.panelWidth) }
            else { d.removeObject(forKey: Keys.panelWidth) }
        }
    }
    /// 聽譯模式的聲音來源（預設：「音樂」App）
    var audioSource: AudioSource {
        get { d.string(forKey: Keys.audioSource).flatMap(AudioSource.init(storageValue:))
                ?? .app(bundleID: "com.apple.Music", name: "音樂") }
        set { d.set(newValue.storageValue, forKey: Keys.audioSource) }
    }
    /// 聽譯模式辨識的語言：來源語言設為自動時用日文
    var speechLanguage: Locale.Language { source.localeLanguage ?? Locale.Language(identifier: "ja") }
    /// 邊講邊翻：辨識中的文字先用 Apple 翻譯顯示暫定譯文（預設開）
    var livePreview: Bool { d.object(forKey: Keys.livePreview) as? Bool ?? true }
    /// 字幕條寬度
    var subtitleWidth: CGFloat {
        get { let w = d.double(forKey: Keys.subtitleWidth); return w > 0 ? CGFloat(w) : 720 }
        set { d.set(Double(newValue), forKey: Keys.subtitleWidth) }
    }
    /// 鎖定框選範圍底下的視窗，只擷取該視窗（預設開）
    var captureWindow: Bool { d.object(forKey: Keys.captureWindow) as? Bool ?? true }
    /// 框選後持續即時翻譯（預設開）
    var liveAfterSelect: Bool { d.object(forKey: Keys.liveAfterSelect) as? Bool ?? true }

    var llmConfig: LLMConfig {
        LLMConfig(backend: backend, baseURL: baseURL, model: model,
                  systemPrompt: systemPrompt, glossary: glossary)
    }
}
