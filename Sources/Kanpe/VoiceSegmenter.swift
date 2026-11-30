import Foundation

/// 一段切好的話：音訊與它在整段聲音裡的起訖秒數
struct Utterance: Sendable {
    var samples: [Float]
    var start: Double
    var end: Double
    var duration: Double { end - start }
}

/// 依停頓把連續的聲音切成一句一句（能量式 VAD，16kHz 單聲道）。
///
/// - 每 20ms 算一次音量。背景音量（noise floor）取最近 3 秒裡比較安靜的那一端（第 15 百分位）：
///   講話時音節之間一定有空隙，所以就算一直有人在講，也能估出背景（安靜、或背景音樂）有多大聲。
/// - 講話後停頓超過 `hangover` 秒就切一句。
/// - 一直沒有停頓（背景音樂很大、搶話）時，最長 `maxLength` 秒就在最安靜的地方強制切。
/// - 外部（串流辨識看到句尾標點）也可以用 `cut(at:)` 要求在某個時間點切。
/// - 背景音樂太大、光看音量分不出人聲時，串流辨識認出字的時間範圍也會用 `hint(speechFrom:to:)` 標成有人講話。
struct VoiceSegmenter {
    static let sampleRate = 16_000.0
    static let frameSize = 320          // 20ms

    var hangover = 0.45                 // 停頓多久算一句講完
    var preRoll = 0.25                  // 句首往前多留一點，免得吃掉第一個音
    var postRoll = 0.15                 // 句尾往後多留一點
    var minSpeech = 0.25                // 有聲音的部分少於這個長度就當成雜音丟掉
    var maxLength = 10.0                // 一句最長多久
    var speechMargin: Float = 10        // 比背景大多少 dB 算人聲
    var minSpeechDB: Float = -55        // 絕對下限：再小聲都不算人聲

    /// samples[0] 在整段聲音裡的位置（樣本數）
    private var bufferStart = 0
    private var samples: [Float] = []
    /// 還沒算完一個 frame 的尾巴從哪裡開始（相對 bufferStart）
    private var nextFrame = 0

    /// 背景音量（dB）
    private(set) var noiseFloor: Float = -60
    /// 最近 3 秒每個 frame 的音量（估背景用）
    private var recentDB: [Float] = []
    private var inSpeech = false
    private var speechRun = 0             // 連續有聲音的 frame 數（還沒進入講話狀態時）
    private var segmentStart = 0          // 這句從哪個樣本開始（絕對位置）
    private var lastSpeechEnd = 0         // 最後一個有聲音的 frame 結束在哪（絕對位置）
    private var speechFrames = 0          // 這句裡有聲音的 frame 數
    /// 每個 frame 的音量（給強制切的時候找最安靜的地方）：(frame 起點, dB)
    private var frameLevels: [(start: Int, db: Float)] = []
    /// 已經切出去的聲音到哪裡為止（絕對位置）；之前的部分不會再切第二次
    private var emittedUntil = 0

    /// 目前收到的聲音總長（秒）
    var now: Double { Double(bufferStart + samples.count) / Self.sampleRate }
    var isInSpeech: Bool { inSpeech }

    /// 加入新的聲音，回傳切好的句子
    mutating func append(_ new: [Float]) -> [Utterance] {
        samples += new
        var out: [Utterance] = []
        while nextFrame + Self.frameSize <= samples.count {
            if let u = process(frameAt: nextFrame) { out.append(u) }
            nextFrame += Self.frameSize
        }
        trim()
        return out
    }

    /// 在 `time` 秒強制切一句（串流辨識看到句子結束時呼叫）；太短或不在講話中就不切
    mutating func cut(at time: Double) -> Utterance? {
        guard inSpeech else { return nil }
        let at = min(Int((time + postRoll) * Self.sampleRate), bufferStart + nextFrame)
        guard at - segmentStart >= Int(0.5 * Self.sampleRate) else { return nil }
        return split(at: at)
    }

    /// 串流辨識在 start～end 秒認出了字：這段一定有人在講話
    mutating func hint(speechFrom start: Double, to end: Double) {
        let e = Int(end * Self.sampleRate)
        guard e > emittedUntil, end > start else { return }
        let s = max(Int((start - preRoll) * Self.sampleRate), emittedUntil, bufferStart)
        if !inSpeech {
            inSpeech = true
            segmentStart = s
            lastSpeechEnd = e
            speechFrames = 0
            speechRun = 0
        } else {
            lastSpeechEnd = max(lastSpeechEnd, e)
        }
        speechFrames += Int((end - start) * Self.sampleRate) / Self.frameSize
    }

    /// 結束：把還在講的那句交出去
    mutating func flush() -> Utterance? {
        guard inSpeech else { return nil }
        inSpeech = false
        let end = min(lastSpeechEnd + Int(postRoll * Self.sampleRate), bufferStart + samples.count)
        return make(from: segmentStart, to: end)
    }

    // MARK: - 內部

    private mutating func process(frameAt offset: Int) -> Utterance? {
        var sum: Float = 0
        for i in offset..<(offset + Self.frameSize) { sum += samples[i] * samples[i] }
        let rms = (sum / Float(Self.frameSize)).squareRoot()
        let db = 20 * log10(max(rms, 1e-7))
        let frameStart = bufferStart + offset
        let frameEnd = frameStart + Self.frameSize

        // 背景音量：往下跟得快、往上跟得慢（講話時不會被拉上去，背景音樂變大時幾秒內跟上）
        recentDB.append(db)
        if recentDB.count > 150 { recentDB.removeFirst(recentDB.count - 150) }
        let sorted = recentDB.sorted()
        noiseFloor = max(sorted[sorted.count * 15 / 100], -70)   // 數位靜音（-140dB）時不要掉到太低
        // 剛開始還不到 1 秒、不知道背景多大聲：先當成安靜（一開頭就在講話時，才不會把人聲當成背景）
        if recentDB.count < 50 { noiseFloor = min(noiseFloor, -60) }

        let isSpeech = db > max(noiseFloor + speechMargin, minSpeechDB)
        frameLevels.append((frameStart, db))

        if !inSpeech {
            speechRun = isSpeech ? speechRun + 1 : 0
            if speechRun >= 3 {   // 連續 60ms 有聲音才算開始講話
                inSpeech = true
                segmentStart = max(bufferStart, frameEnd - 3 * Self.frameSize - Int(preRoll * Self.sampleRate))
                lastSpeechEnd = frameEnd
                speechFrames = 3
                speechRun = 0
            }
            return nil
        }

        if isSpeech {
            lastSpeechEnd = frameEnd
            speechFrames += 1
        }
        // 停頓夠久：這句講完了
        if frameEnd - lastSpeechEnd >= Int(hangover * Self.sampleRate) {
            inSpeech = false
            return make(from: segmentStart, to: lastSpeechEnd + Int(postRoll * Self.sampleRate))
        }
        // 太長：在後半段最安靜的地方切
        if frameEnd - segmentStart >= Int(maxLength * Self.sampleRate) {
            let lo = segmentStart + Int(maxLength * 0.4 * Self.sampleRate)
            let quietest = frameLevels.filter { $0.start >= lo }.min { $0.db < $1.db }?.start ?? frameStart
            return split(at: quietest + Self.frameSize / 2)
        }
        return nil
    }

    /// 在 `at` 切開：前面交出去，後面繼續當成講話中的下一句
    private mutating func split(at: Int) -> Utterance? {
        let u = make(from: segmentStart, to: at)
        segmentStart = at
        // 切點之後還有多少有聲音的 frame
        speechFrames = frameLevels.filter { $0.start >= at && $0.db > max(noiseFloor + speechMargin, minSpeechDB) }.count
        if lastSpeechEnd < at { lastSpeechEnd = at }
        return u
    }

    private mutating func make(from: Int, to: Int) -> Utterance? {
        let a = max(from, bufferStart, emittedUntil) - bufferStart
        let b = min(to, bufferStart + samples.count) - bufferStart
        guard b > a else { return nil }
        emittedUntil = bufferStart + b
        let speech = Double(speechFrames * Self.frameSize) / Self.sampleRate
        guard speech >= minSpeech else { return nil }
        return Utterance(samples: Array(samples[a..<b]),
                         start: Double(bufferStart + a) / Self.sampleRate,
                         end: Double(bufferStart + b) / Self.sampleRate)
    }

    /// 丟掉用不到的舊聲音（只留這句和句首前一點點）
    private mutating func trim() {
        // 沒在講話時也多留 10 秒：背景音樂大時只能靠串流辨識的 hint 知道哪裡有人講話，
        // 而它的結果可能晚好幾秒才到（16kHz 的 10 秒只佔 640KB）
        let keepFrom = inSpeech ? segmentStart : bufferStart + nextFrame - Int(10 * Self.sampleRate)
        let drop = max(0, min(keepFrom - bufferStart, nextFrame))
        guard drop > Int(Self.sampleRate) else { return }   // 累積超過一秒才整理，免得一直搬記憶體
        samples.removeFirst(drop)
        bufferStart += drop
        nextFrame -= drop
        frameLevels.removeAll { $0.start < bufferStart }
    }
}
