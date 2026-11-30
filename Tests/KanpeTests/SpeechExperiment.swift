import AVFAudio
import Foundation
import QuartzCore
import Testing
@testable import Kanpe

/// 聽譯正確率／延遲實驗（比較快速／準確模式在不同背景音樂大小下的表現）。
/// 跑一次要一兩分鐘，平常略過：`KANPE_EXPERIMENT=1 ./test.sh --filter SpeechExperiment`
@Suite(.enabled(if: ProcessInfo.processInfo.environment["KANPE_EXPERIMENT"] != nil))
struct SpeechExperiment {
    static let rate = 16_000.0

    /// （聲音速度, 唸的文字, 正確文字）。這台只有 Kyoko 能合成，
    /// 用變速（音高跟著變）模擬低沉（0.82）和尖細（1.18）的角色
    static let script: [(speed: Double, say: String, ref: String)] = [
        (1.0, "あまみはるかです！今日もレッスン頑張ります！", "天海春香です！今日もレッスン頑張ります！"),
        (0.82, "きさらぎちはやさん、次の収録は何時からですか？", "如月千早さん、次の収録は何時からですか？"),
        (1.18, "ちょっと待って、まだ衣装の準備ができてないの。", "ちょっと待って、まだ衣装の準備ができてないの。"),
        (1.0, "大丈夫、みんなで一緒にステージに立ちましょう。", "大丈夫、みんなで一緒にステージに立ちましょう。"),
        (0.82, "ほしいみきさんはどこに行ったんですか？", "星井美希さんはどこに行ったんですか？"),
        (1.18, "屋上で昼寝してたよ。本当にマイペースなんだから。", "屋上で昼寝してたよ。本当にマイペースなんだから。"),
    ]
    static let names = ["天海春香", "如月千早", "星井美希"]

    struct Audio { var samples: [Float]; var lineStarts: [Double] = []; var lineEnds: [Double] }

    /// 用不同聲音合成每一句，中間停頓 1.2 秒，可選擇混入「背景音樂」（和弦＋噪音）
    static func makeAudio(music: Float) throws -> Audio {
        let dir = FileManager.default.temporaryDirectory.appending(path: "kanpe-exp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var samples = [Float](repeating: 0, count: Int(rate * 0.5))
        var ends: [Double] = []
        var starts: [Double] = []
        for (i, line) in script.enumerated() {
            let url = dir.appending(path: "\(i).wav")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = ["-v", "Kyoko", "-o", url.path, "--file-format=WAVE", "--data-format=LEF32@16000", line.say]
            try p.run(); p.waitUntilExit()
            let f = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
            try f.read(into: buf)
            starts.append(Double(samples.count) / rate)
            let raw = Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
            #expect(raw.count > Int(rate), "合成失敗：\(line.say)")
            // 變速：線性內插重新取樣
            let outCount = Int(Double(raw.count) / line.speed)
            for k in 0..<outCount {
                let x = Double(k) * line.speed
                let i0 = min(Int(x), raw.count - 1), i1 = min(i0 + 1, raw.count - 1)
                let frac = Float(x - Double(i0))
                samples.append(raw[i0] * (1 - frac) + raw[i1] * frac)
            }
            ends.append(Double(samples.count) / rate)
            samples += [Float](repeating: 0, count: Int(rate * 1.2))
        }
        if music > 0 {
            // 語音的 RMS（只算有聲音的部分）
            let voiced = samples.filter { abs($0) > 0.01 }
            let speechRMS = (voiced.reduce(0) { $0 + $1 * $1 } / Float(max(voiced.count, 1))).squareRoot()
            let chords: [[Double]] = [[261.6, 329.6, 392.0], [220.0, 261.6, 329.6], [174.6, 220.0, 261.6], [196.0, 246.9, 293.7]]
            var bg = [Float](repeating: 0, count: samples.count)
            var rng = SystemRandomNumberGenerator()
            var lp: Float = 0
            for n in 0..<bg.count {
                let t = Double(n) / rate
                let chord = chords[Int(t / 2) % chords.count]
                var v = 0.0
                for f in chord { v += sin(2 * .pi * f * t) + 0.4 * sin(4 * .pi * f * t) + 0.5 * sin(.pi * f * t) }
                // 鼓：每 0.5 秒一下衰減的噪音
                let beat = t.truncatingRemainder(dividingBy: 0.5)
                let white = Float.random(in: -1...1, using: &rng)
                lp = lp * 0.9 + white * 0.1
                bg[n] = Float(v / 6) + lp * 2 + white * Float(exp(-beat * 30)) * 0.8
            }
            let bgRMS = (bg.reduce(0) { $0 + $1 * $1 } / Float(bg.count)).squareRoot()
            let gain = speechRMS * music / bgRMS
            for n in 0..<samples.count { samples[n] += bg[n] * gain }
        }
        return Audio(samples: samples, lineStarts: starts, lineEnds: ends)
    }

    static func strip(_ s: String) -> [Character] {
        s.filter { !$0.isPunctuation && !$0.isWhitespace && !SubtitlePunctuation.terminators.contains($0) }.map { $0 }
    }

    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var prev = Array(0...b.count)
        for i in 1...max(a.count, 1) where !a.isEmpty {
            var cur = [i] + [Int](repeating: 0, count: b.count)
            for j in 1...max(b.count, 1) where !b.isEmpty {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return a.isEmpty ? b.count : prev[b.count]
    }

    struct Result { var text: String; var cer: Double; var names: Int; var delays: [Double] }

    @available(macOS 26.0, *)
    @MainActor
    /// - Parameter pipeline: true＝新做法（切句後逐句重新辨識）；false＝舊做法（只用串流辨識的定案文字）
    static func run(_ audio: Audio, model: SpeechModel, realtime: Bool, pipeline: Bool = true) async throws -> Result {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        var lines: [(text: String, at: Double)] = []
        var finals: [String] = []
        let t0 = CFAbsoluteTimeGetCurrent()
        let p = ListeningPipeline(language: Locale.Language(identifier: "ja"), streamingModel: model)
        var session: SpeechSession?
        if pipeline {
            p.onLine = { text, _, _ in lines.append((text, CFAbsoluteTimeGetCurrent() - t0)) }
            if ProcessInfo.processInfo.environment["KANPE_DEBUG"] != nil {
                p.onDebug = { print(String(format: "[%5.2f] ", CFAbsoluteTimeGetCurrent() - t0) + $0) }
            }
            try await p.start()
        } else {
            let s = try await SpeechSession.make(language: Locale.Language(identifier: "ja"), model: model)
            s.onFinal = { finals.append($0.string) }
            try await s.start()
            session = s
        }
        let chunk = Int(rate / 10)
        var pos = 0
        while pos < audio.samples.count {
            let n = min(chunk, audio.samples.count - pos)
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            buf.frameLength = AVAudioFrameCount(n)
            audio.samples.withUnsafeBufferPointer { src in
                buf.floatChannelData![0].update(from: src.baseAddress! + pos, count: n)
            }
            if let session { session.feed(buf) } else { p.feed(buf) }
            pos += n
            if realtime {
                // 照絕對時間排程，避免每次 sleep 的誤差累積（餵得比真實播放慢）
                let due = t0 + Double(pos) / rate
                let wait = due - CFAbsoluteTimeGetCurrent()
                if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
                p.tick(now: CACurrentMediaTime())
            } else if pipeline {
                await Task.yield()
            }
        }
        if let session { await session.finish() } else { await p.finish() }
        let text = pipeline ? lines.map(\.text).joined() : finals.joined()
        let ref = strip(script.map(\.ref).joined())
        let cer = Double(editDistance(strip(text), ref)) / Double(ref.count)
        let names = names.filter { text.contains($0) }.count
        let keys = ["頑張", "収録", "衣装", "ステージ", "どこに", "昼寝"]
        let delays = zip(keys, audio.lineEnds).map { key, end in
            lines.first(where: { $0.text.contains(key) }).map { $0.at - end } ?? .nan
        }
        return Result(text: pipeline ? lines.map(\.text).joined(separator: " / ") : text, cer: cer, names: names, delays: delays)
    }

    @MainActor
    @Test func compareModels() async throws {
        guard #available(macOS 26.0, *) else { return }
        var report = ""
        for music: Float in [0, 0.25, 0.5, 1.0] {
            let audio = try Self.makeAudio(music: music)
            for pipeline in [false, true] {
                let r = try await Self.run(audio, model: .fast, realtime: false, pipeline: pipeline)
                report += String(format: "音樂 %.1f  %@  CER %.1f%%  人名 %d/3  %@\n",
                                 music, pipeline ? "新：逐句重新辨識" : "舊：只用串流", r.cer * 100, r.names, r.text)
            }
        }
        // 延遲：照真實速度播放，每句講完到正式字幕出現的時間
        for music: Float in [0, 0.25, 0.5, 1.0] {
            let audio = try Self.makeAudio(music: music)
            let r = try await Self.run(audio, model: .fast, realtime: true)
            let d = r.delays.map { $0.isNaN ? "—" : String(format: "%.1f", $0) }.joined(separator: " ")
            let ok = r.delays.filter { !$0.isNaN }
            let avg = ok.isEmpty ? 0 : ok.reduce(0, +) / Double(ok.count)
            report += String(format: "延遲（即時，音樂 %.1f）：平均 %.2fs（%d/6 句）[%@]  CER %.1f%%\n", music, avg, ok.count, d, r.cer * 100)
        }
        print("===== 新舊比較 =====\n" + report)
    }

    /// 匯出每一句的音檔（前後各留 0.3 秒，和 App 裡成句後重新辨識那一句的情況一樣），給 Whisper 比較用
    @Test func exportSegments() throws {
        guard let out = ProcessInfo.processInfo.environment["KANPE_EXPORT"] else { return }
        let dir = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.rate, channels: 1, interleaved: false)!
        for music: Float in [0, 0.5, 1.0] {
            let audio = try Self.makeAudio(music: music)
            for i in Self.script.indices {
                let a = max(0, Int((audio.lineStarts[i] - 0.3) * Self.rate))
                let b = min(audio.samples.count, Int((audio.lineEnds[i] + 0.3) * Self.rate))
                let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(b - a))!
                buf.frameLength = AVAudioFrameCount(b - a)
                audio.samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress! + a, count: b - a) }
                let url = dir.appending(path: String(format: "m%.1f-%d.wav", music, i))
                let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.rate,
                                               AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                               AVLinearPCMIsFloatKey: false]
                let f = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                try f.write(from: buf)
            }
        }
        try Self.script.map(\.ref).joined(separator: "\n").write(to: dir.appending(path: "refs.txt"), atomically: true, encoding: .utf8)
    }

    /// 用 Apple 辨識匯出的每一句音檔（和 Whisper 用同一批檔案比較）
    @MainActor
    @Test func appleOnSegments() async throws {
        guard #available(macOS 26.0, *), let out = ProcessInfo.processInfo.environment["KANPE_EXPORT"] else { return }
        let dir = URL(fileURLWithPath: out)
        var report = ""
        for model in SpeechModel.allCases {
            for music in ["0.0", "0.5", "1.0"] {
                var errs = 0, total = 0
                var texts: [String] = []
                var times: [Double] = []
                for i in Self.script.indices {
                    let session = try await SpeechSession.make(language: Locale.Language(identifier: "ja"), model: model)
                    var finals: [String] = []
                    session.onFinal = { finals.append($0.string) }
                    try await session.start()
                    let f = try AVAudioFile(forReading: dir.appending(path: "m\(music)-\(i).wav"))
                    let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
                    try f.read(into: buf)
                    let t = CFAbsoluteTimeGetCurrent()
                    session.feed(buf)
                    await session.finish()
                    times.append(CFAbsoluteTimeGetCurrent() - t)
                    let text = finals.joined()
                    let ref = Self.strip(Self.script[i].ref)
                    errs += Self.editDistance(Self.strip(text), ref)
                    total += ref.count
                    texts.append(text)
                }
                let names = Self.names.filter { texts.joined().contains($0) }.count
                report += String(format: "Apple %@  音樂 %@  CER %.1f%%  人名 %d/3  每句 %.0fms  %@\n", model.title, music,
                                 Double(errs) / Double(total) * 100, names,
                                 times.reduce(0, +) / Double(times.count) * 1000, texts.joined(separator: " / "))
            }
        }
        print("===== Apple 逐句 =====\n" + report)
    }

    @MainActor
    @Test func debugPipeline() async throws {
        guard #available(macOS 26.0, *), let m = ProcessInfo.processInfo.environment["KANPE_DEBUG"], let music = Float(m) else { return }
        let audio = try Self.makeAudio(music: music)
        print("句子時間：" + zip(audio.lineStarts, audio.lineEnds).map { String(format: "%.1f～%.1f", $0, $1) }.joined(separator: "  "))
        let r = try await Self.run(audio, model: .fast, realtime: true)
        print(String(format: "CER %.1f%%", r.cer * 100))
    }
}
