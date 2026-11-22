import CoreGraphics
import Foundation
import Vision

/// Vision 文字辨識，並把一行一行的結果整理成段落
enum OCR {
    static func recognize(_ image: CGImage, source: SourceLanguage) async throws -> String {
        let languages = source.ocrLanguages
        let auto = source == .auto
        return try await Task.detached(priority: .userInitiated) {
            try perform(image, languages: languages, autoDetect: auto)
        }.value
    }

    /// 第一次呼叫 Vision 會載入模型（幾百 ms），啟動時先跑一次空白圖
    static func prewarm() {
        let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)
        ctx?.setFillColor(gray: 1, alpha: 1)
        ctx?.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
        guard let image = ctx?.makeImage() else { return }
        _ = try? perform(image, languages: ["ja-JP", "en-US"], autoDetect: false)
    }

    private static func perform(_ image: CGImage, languages: [String], autoDetect: Bool) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = languages
        if autoDetect { request.automaticallyDetectsLanguage = true }

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        return assemble(request.results ?? [])
    }

    // MARK: - 排版整理

    private struct Line {
        var text: String
        var box: CGRect   // Vision 正規化座標，左下原點
    }

    private static func assemble(_ observations: [VNRecognizedTextObservation]) -> String {
        var lines: [Line] = observations.compactMap { obs in
            guard let s = obs.topCandidates(1).first?.string,
                  !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return Line(text: s, box: obs.boundingBox)
        }
        guard !lines.isEmpty else { return "" }

        // 由上到下排序
        lines.sort { $0.box.midY > $1.box.midY }

        // 同一列（垂直方向重疊）的片段合併，左到右
        var rows: [Line] = []
        var group: [Line] = []
        func flush() {
            guard !group.isEmpty else { return }
            group.sort { $0.box.minX < $1.box.minX }
            var merged = group[0]
            for item in group.dropFirst() {
                let sep = (isCJK(merged.text.last) && isCJK(item.text.first)) ? "　" : "  "
                merged.text += sep + item.text
                merged.box = merged.box.union(item.box)
            }
            rows.append(merged)
            group.removeAll()
        }
        for line in lines {
            if let ref = group.first,
               abs(ref.box.midY - line.box.midY) < min(ref.box.height, line.box.height) * 0.5 {
                group.append(line)
            } else {
                flush()
                group.append(line)
            }
        }
        flush()

        // 自動換行的接回去：上一行寬度接近最寬、沒有句尾標點、行距正常
        let maxWidth = rows.map(\.box.width).max() ?? 1
        let terminators: Set<Character> = ["。", "！", "？", "!", "?", ".", "」", "』", "）", ")", "…", ":", "：", "♪"]
        var out = rows[0].text
        for i in 1..<rows.count {
            let prev = rows[i - 1]
            let cur = rows[i]
            let gap = prev.box.minY - cur.box.maxY
            let lineHeight = min(prev.box.height, cur.box.height)
            let endsSentence = prev.text.last.map { terminators.contains($0) } ?? true
            let wrapped = prev.box.width >= maxWidth * 0.75 && !endsSentence && gap <= lineHeight * 0.9
            if wrapped {
                let joiner = (isCJK(prev.text.last) || isCJK(cur.text.first)) ? "" : " "
                out += joiner + cur.text
            } else {
                out += (gap > lineHeight * 1.2 ? "\n\n" : "\n") + cur.text
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isCJK(_ c: Character?) -> Bool {
        guard let scalar = c?.unicodeScalars.first?.value else { return false }
        switch scalar {
        case 0x3000...0x30FF,   // 標點、假名
             0x3400...0x9FFF,   // 漢字
             0xF900...0xFAFF,
             0xFF00...0xFFEF,   // 全形
             0xAC00...0xD7AF:   // 韓文
            return true
        default:
            return false
        }
    }
}
