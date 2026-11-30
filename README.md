<p align="center">
  <img src="design/icon-options/option-1.png" width="128" alt="Kanpe 圖示">
</p>

# Kanpe（カンペ）

玩日文遊戲時即時看懂對話的 macOS 選單列小工具。框選畫面上的對話框，Kanpe 就會持續讀取、OCR、翻譯成**台灣繁體中文**，譯文浮在旁邊，不搶遊戲的焦點。整條流程都在本機執行。

名字取自日文「カンペ」：節目裡舉在鏡頭外給演出者看的提詞板。在旁邊默默給你看，不打斷演出。

```
⌥⇧T 框選 ─▶ ScreenCaptureKit 擷取 ─▶ Vision OCR ─▶ Apple 翻譯 / 本地 LLM ─▶ 浮動視窗
```

## 功能

- **即時翻譯**：框選後持續讀取該區域，對話換句約 0.4 秒內自動更新譯文；畫面不變時不會重複辨識或翻譯
- **聽譯模式（聲音翻譯）**：聽廣播劇 CD、動畫等 App 播放的聲音，即時語音辨識後翻譯成字幕條；只擷取你選的那個 App 的聲音，不需要麥克風
- **鎖定視窗**：只擷取框選處的那個視窗，被瀏覽器、聊天視窗蓋住也照常翻譯；遊戲視窗移動時框選範圍跟著走
- **不打斷遊戲**：框選遮罩與結果視窗都不會讓遊戲失去焦點
- **三種翻譯引擎**（選單列可切換）
  - **Apple 翻譯**：系統內建、離線，最快（每句約 40～60ms）
  - **本地 LLM**：Ollama 或 OpenAI 相容 API（LM Studio、`mlx_lm.server`），串流顯示
  - **兩段式**：Apple 譯文先出，LLM 跑完後再換成比較自然的版本
- 結果視窗可拖曳移動、拖曳左右邊緣調寬度（會記住）、文字置中、複製譯文、顯示／隱藏原文
- 遇到還沒下載的語言不會自動跳窗，結果視窗會顯示「下載」按鈕
- 快取：同一句話不重翻；狀態列顯示每一段耗時，例如 `即時 · OCR 60ms · Apple 45ms`
- LLM 可以設定系統提示詞和專有名詞對照表

## 快捷鍵

| 功能 | Mac 鍵盤 | Windows 鍵盤 |
|---|---|---|
| 框選並開始翻譯 | ⌥⇧T | Alt + Shift + T |
| 開始／停止上次區域的即時翻譯 | ⌥⇧L | Alt + Shift + L |
| 翻譯上次區域（即時模式中：強制重新辨識） | ⌥⇧R | Alt + Shift + R |
| 開始／停止聽譯（聲音翻譯） | ⌥⇧A | Alt + Shift + A |
| 取消框選／關閉結果視窗 | Esc | Esc |

## 需求

- macOS 15 以上（聽譯模式需要 macOS 26；macOS 26 以上 Apple 翻譯也會走更快的路徑）
- Swift 6 工具鏈：Xcode 16 以上，或只裝 Command Line Tools 也可以

## 編譯與執行

```bash
git clone https://github.com/yui1227/kanpe.git
cd kanpe
./make-cert.sh        # （建議）建立自簽簽章憑證，重編後不必重新授權螢幕錄製
./build.sh run        # 編譯、打包成 build/Kanpe.app，並開啟
```

- `build.sh` 簽章時依序使用：Apple Development／Developer ID 憑證 → `make-cert.sh` 建立的「Kanpe Local Signing」→ ad-hoc。前兩者的 designated requirement 綁定憑證而不是程式內容，重編後權限不會失效；ad-hoc 每次重編都要重新授權。
- 自簽憑證在鑰匙圈裡會顯示「不受信任」，這是正常的，不需要改系統信任設定。移除：`security delete-identity -c "Kanpe Local Signing"`

## 第一次使用

1. **螢幕錄製權限**：第一次啟動會要求授權。到「系統設定 › 隱私權與安全性 › 螢幕與系統錄音」打開 Kanpe，然後重開 App。
2. **下載翻譯語言**：第一次翻譯某個語言時，結果視窗會出現「下載」按鈕；也可以先到「系統設定 › 一般 › 語言與地區 › 翻譯語言」下載**日文**和**中文（繁體）**。
3. （選用）**本地 LLM**：
   ```bash
   brew install ollama
   ollama serve &
   ollama pull qwen2.5:3b      # 小模型比較快；要品質可以換 7b、14b
   ```
   在「設定…」裡選後端、填模型名稱，按「測試並預熱模型」。

主要玩日文遊戲的話，建議把選單列的「來源語言」從「自動偵測」改成「日文」，畫面上夾雜英文 UI 時比較不會誤判。

## 運作方式

### 即時翻譯
- 用 `SCStream` 只錄框選區域（每秒最多 10 張；畫面沒變時系統不送新畫面）。
- 每張畫面切成 48×16 格算平均亮度，有變化且穩定 0.2 秒後才跑 OCR（字一個一個跑出來時不會翻到半句；持續變化最多等 0.8 秒）。
- OCR 結果和上一句相同（長句容許一兩個辨識誤差）就不重翻；換句時取消還沒翻完的上一句。

### 聽譯模式（聲音翻譯）
- 選單列 › 聲音來源：選要聽的 App（預設是「音樂」，用來播廣播劇 CD），或「所有 App 的聲音」。選了就會開始聽，之後用 ⌥⇧A 開關。
- 用 ScreenCaptureKit 只擷取那個 App 的聲音（16kHz 單聲道），用的是螢幕錄製權限，不需要麥克風權限；Kanpe 自己的聲音不會被擷取。
- 語音辨識用 macOS 26 的 `SpeechAnalyzer` / `SpeechTranscriber`，完全在本機執行。辨識語言跟著「來源語言」，自動偵測時用日文。語音模型沒下載時，字幕條會顯示「下載」按鈕。
- **邊講邊翻**：辨識中的文字每次更新就先用 Apple 翻譯（每次幾十毫秒）顯示灰色斜體的暫定譯文，成句後換成正式譯文。實測開口後約 1.2 秒就看得到大意，比整句成句早約 2.5 秒。可在設定關閉。
- **切句後逐句重新辨識**：串流辨識只負責「辨識中」的暫定文字；正式字幕是把聲音切成一句一句後，每句交給一個新的辨識（準確模式）單獨辨識。串流辨識在長時間、多人對話時會漏句、被前後文帶偏，單獨辨識一句準很多，每句只多約 50～100ms。
  - 切句（`VoiceSegmenter`）：每 20ms 算音量，背景音量取最近 3 秒比較安靜的那一端；講話後停頓 0.45 秒就切。串流辨識看到句尾標點時也會在那裡切；背景音樂大、聽不出停頓時，串流辨識認出字的時間範圍也會標成有人講話；最長 10 秒強制切。
  - 重新辨識沒結果時，退回用串流辨識在那段時間認出的字。
- 實測（合成語音、三種音色、照真實速度播放）：

  | 背景音樂 | 只用串流辨識（舊） | 逐句重新辨識（新） | 每句講完到出現 |
  |---|---|---|---|
  | 無 | 錯字率 46% | 2.6% | 約 0.5 秒 |
  | 小聲（約 −12dB，一般廣播劇） | 37% | 4.3% | 約 0.4 秒 |
  | 大聲（約 −6dB） | 31% | 25% | 0.4～7 秒，不穩定 |
  | 跟人聲一樣大 | 38% | 39% | 不穩定 |

  背景音樂太大時聽不出停頓，切句只能靠串流辨識，效果和舊做法差不多。
- 用 LLM 或兩段式翻譯時，會在提示詞補充「這是語音辨識結果，可能有同音字、聽錯的字」，讓模型依上下文修正後再翻。
- 試過但沒有採用：專有名詞提示（`AnalysisContext.contextualStrings`）對 `SpeechTranscriber` 沒有效果；`DictationTranscriber`（Siri 聽寫模型）吃得進提示、人名寫得對，但多人對話時會整句漏掉（錯字率約 75%）。所以角色名等專有名詞目前常會被辨識成別的字。
- 字幕條預設在螢幕下方中央，顯示最近 3 句（設定可改 1～8 句），原文置中、可拖曳、可拉寬，翻譯引擎與快取和畫面翻譯共用（兩段式時先出 Apple 譯文，LLM 好了再替換）。
- 限制：廣播劇的背景音樂、音效、多人搶話、氣音與喊叫會降低辨識率；需要 macOS 26。

### 鎖定視窗擷取
- 框選時鎖定框選範圍中心點底下最上層的一般視窗，之後用 `SCContentFilter(desktopIndependentWindow:)` 只擷取那個視窗的那一塊。
- 視窗最小化、隱藏或切到其他桌面（例如全螢幕遊戲的 Space）時拍不到內容，會顯示「找不到鎖定的視窗」。
- 可在設定關閉「只擷取框選處的視窗」，改回擷取螢幕範圍。

### Apple 翻譯
- macOS 26 以上且語言已下載：直接用 `TranslationSession(installedSource:target:)`，不經 SwiftUI；啟動時先預熱模型。
- 語言未下載：使用者按「下載」後開一個一般視窗，透過 `.translationTask` 呼叫 `prepareTranslation()` 顯示系統下載提示，完成後把焦點還給原本的 App。
- macOS 15：沿用結果視窗裡 `.translationTask` + continuation 的橋接。

## 速度調整

- 要最快：用 **Apple 翻譯**，框選範圍盡量只包住文字
- 用 LLM 的話：
  - 選小模型（1.5B～4B instruct），不要用推理（thinking）模型。程式已經送出 `think: false`，並會濾掉 `<think>` 內容
  - Ollama 已設 `keep_alive: -1` 讓模型常駐；App 啟動和切換引擎時會先預熱
  - 想再快一點可以試 LM Studio 的 MLX 後端（選「OpenAI 相容」，網址 `http://localhost:1234`）
  - 系統提示詞和對照表越短，首字延遲越低

## 測試

- `./test.sh`：單元測試（不需要權限）：OCR、自動換行接回段落、語言偵測、Apple 翻譯語言對應、即時模式的文字比對與畫面變化偵測、聽譯切句（停頓、背景噪音、強制切）、用系統日文語音合成廣播劇照真實速度跑「串流辨識＋切句 → 逐句重新辨識 → 翻譯」、LLM `<think>` 過濾、快取。
- `KANPE_EXPERIMENT=1 ./test.sh --filter SpeechExperiment`：聽譯正確率／延遲實驗（舊做法 vs 逐句重新辨識，四種背景音樂大小），跑一兩分鐘，平常略過。
- `./build.sh selftest`：以 App 身分啟動自我測試（需要先授權螢幕錄製）：每個螢幕的擷取座標、OCR、排除自身視窗、Apple 翻譯兩條路徑、即時翻譯端對端延遲、鎖定視窗（被遮住、移動、關閉）、聽譯模式（Kanpe 播放合成語音、只擷取 Kanpe 的聲音走完整條流程，含邊講邊翻）、結果視窗錨點與拖曳調寬、框選焦點。結果寫在 `~/Library/Logs/Kanpe/selftest.log`。

## 程式結構

| 檔案 | 內容 |
|---|---|
| `App.swift` / `AppDelegate.swift` | 進入點、選單列、全域快捷鍵綁定 |
| `HotKey.swift` | Carbon `RegisterEventHotKey`（不需要輔助使用權限） |
| `SelectionOverlay.swift` | 全螢幕框選遮罩（non-activating panel，支援多螢幕） |
| `ScreenCapture.swift` | 擷取目標（螢幕範圍／鎖定視窗）、座標換算、找視窗 |
| `LiveCapture.swift` | 即時模式的 `SCStream`、畫面變化偵測與去彈跳、文字比對 |
| `AudioCapture.swift` | 聽譯模式：用 ScreenCaptureKit 擷取指定 App 的聲音 |
| `SpeechSession.swift` | 語音辨識（SpeechAnalyzer）：串流、帶時間的結果、單句辨識 |
| `VoiceSegmenter.swift` | 依停頓把聲音切成一句一句 |
| `ListeningPipeline.swift` | 聽譯辨識流程：串流 + 切句 + 逐句重新辨識 |
| `Listening.swift` | 聽譯流程控制與字幕條 |
| `OCR.swift` | Vision 文字辨識，把自動換行接回段落 |
| `Languages.swift` | 來源語言偵測、Apple 翻譯語言對應、快取 |
| `AppleTranslator.swift` | Apple 翻譯（直接 session／SwiftUI 橋接）與語言下載視窗 |
| `LLMTranslator.swift` | Ollama / OpenAI 相容 API 串流翻譯、預熱 |
| `ResultPanel.swift` | 浮動結果視窗（錨點、拖曳調寬、下載按鈕） |
| `TranslatorController.swift` | 串起整條流程、即時模式與計時 |
| `SettingsView.swift` / `Settings.swift` | 設定視窗與預設值 |
| `SelfTest.swift` | `--selftest` 自我測試 |
| `design/` | App 圖示產生器（`make-icns.sh <方案>` 產生 `Resources/AppIcon.icns`） |

## 已知限制

- Vision 對**直書**日文的辨識不好
- 快捷鍵目前寫死。被其他 App 佔用的話，請改 `AppDelegate.swift` 裡的按鍵碼
- 少數遊戲的繪製方式可能讓視窗擷取拍到黑畫面，這時可在設定關閉「只擷取框選處的視窗」

## 授權

[MIT](LICENSE)
