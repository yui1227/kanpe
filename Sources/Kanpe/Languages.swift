import Foundation
import NaturalLanguage
@preconcurrency import Translation

enum TranslatorError: LocalizedError {
    case unsupportedLanguage(String)
    case unsupportedPair(String, String)
    case notInstalled(String, String)
    /// 語言還沒下載：不自動跳下載視窗，交給結果視窗上的「下載」按鈕
    case needsDownload(Locale.Language, Locale.Language)

    var errorDescription: String? {
        switch self {
        case .unsupportedLanguage(let l):
            return "Apple 翻譯不支援來源語言：\(l)"
        case .unsupportedPair(let a, let b):
            return "Apple 翻譯不支援 \(a) → \(b)"
        case .needsDownload(let a, let b):
            return "尚未下載翻譯語言 \(LanguageDetect.displayName(a)) → \(LanguageDetect.displayName(b))"
        case .notInstalled(let a, let b):
            return "尚未下載翻譯語言 \(a) → \(b)（系統設定 › 一般 › 語言與地區 › 翻譯語言）"
        }
    }
}

/// 從 OCR 文字判斷來源語言
enum LanguageDetect {
    static func detect(_ text: String) -> Locale.Language {
        var hasKana = false
        var hasHangul = false
        for s in text.unicodeScalars {
            switch s.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F: hasKana = true
            case 0xAC00...0xD7AF, 0x1100...0x11FF: hasHangul = true
            default: break
            }
        }
        // 有假名就一定是日文（NLLanguageRecognizer 遇到漢字多的短句容易判成中文）
        if hasKana { return Locale.Language(identifier: "ja") }
        if hasHangul { return Locale.Language(identifier: "ko") }

        let r = NLLanguageRecognizer()
        r.languageConstraints = [.english, .japanese, .korean, .simplifiedChinese, .traditionalChinese,
                                 .french, .german, .spanish, .italian, .portuguese, .russian]
        r.processString(text)
        guard let lang = r.dominantLanguage else { return Locale.Language(identifier: "en") }
        if lang == .simplifiedChinese { return Locale.Language(identifier: "zh-Hans") }
        if lang == .traditionalChinese { return Locale.Language(identifier: "zh-Hant") }
        return Locale.Language(identifier: lang.rawValue)
    }

    static func isTraditionalChinese(_ l: Locale.Language) -> Bool {
        l.maximalIdentifier.hasPrefix("zh-Hant")
    }

    static func displayName(_ l: Locale.Language) -> String {
        Locale.current.localizedString(forIdentifier: l.minimalIdentifier) ?? l.minimalIdentifier
    }
}

/// Apple Translation 支援的語言是 "ja"、"zh-TW" 這種形式（maximalIdentifier 為 ja-Jpan-JP、zh-Hant-TW），
/// 用 maximalIdentifier 把 "ja"、"zh-Hant" 對應過去。
@MainActor
enum TranslationLanguages {
    private static var supported: [Locale.Language]?
    private static var resolvedTarget: Locale.Language?
    private static var installedPairs: Set<String> = []

    static func supportedList() async -> [Locale.Language] {
        if let s = supported { return s }
        let s = await fetchSupported()
        if !s.isEmpty { supported = s }
        return s
    }

    // LanguageAvailability 不是 Sendable，在 nonisolated 函式內建立、使用，不跨 actor
    private nonisolated static func fetchSupported() async -> [Locale.Language] {
        await LanguageAvailability().supportedLanguages
    }

    nonisolated static func status(_ source: Locale.Language,
                                   _ target: Locale.Language) async -> LanguageAvailability.Status {
        await LanguageAvailability().status(from: source, to: target)
    }

    static func normalize(_ lang: Locale.Language) async -> Locale.Language? {
        let list = await supportedList()
        if list.isEmpty { return lang }
        let maximal = lang.maximalIdentifier
        if let m = list.first(where: { $0.maximalIdentifier == maximal }) { return m }
        let script = Locale.Language(identifier: maximal).script
        if let m = list.first(where: {
            $0.languageCode == lang.languageCode
                && Locale.Language(identifier: $0.maximalIdentifier).script == script
        }) { return m }
        // 中文簡繁不要互相替代，其他語言（例如 en-GB / en-US）可以
        if lang.languageCode == .chinese { return nil }
        return list.first { $0.languageCode == lang.languageCode }
    }

    /// 目標：台灣繁體中文（對應到支援清單裡的 zh-TW）
    static func target() async -> Locale.Language {
        if let t = resolvedTarget { return t }
        let want = Locale.Language(identifier: "zh-Hant-TW")
        let t = await normalize(want) ?? want
        resolvedTarget = t
        return t
    }

    private static func key(_ s: Locale.Language, _ t: Locale.Language) -> String {
        s.maximalIdentifier + ">" + t.maximalIdentifier
    }

    /// 回傳 true 表示語言已下載；false 表示需要下載
    static func checkPair(_ source: Locale.Language, _ target: Locale.Language) async throws -> Bool {
        let k = key(source, target)
        if installedPairs.contains(k) { return true }
        switch await status(source, target) {
        case .installed:
            installedPairs.insert(k)
            return true
        case .supported:
            return false
        case .unsupported:
            throw TranslatorError.unsupportedPair(LanguageDetect.displayName(source),
                                                  LanguageDetect.displayName(target))
        @unknown default:
            return true
        }
    }

    /// 語言被刪除時（翻譯回報 notInstalled）清掉快取
    static func forget(_ source: Locale.Language, _ target: Locale.Language) {
        installedPairs.remove(key(source, target))
    }
}

/// 簡單的 LRU-ish 快取：同一句話不重翻
final class TranslationCache {
    private var dict: [String: String] = [:]
    private var order: [String] = []
    private let limit = 400

    func get(_ key: String) -> String? { dict[key] }

    func set(_ key: String, _ value: String) {
        if dict[key] == nil {
            order.append(key)
            if order.count > limit {
                dict.removeValue(forKey: order.removeFirst())
            }
        }
        dict[key] = value
    }
}
