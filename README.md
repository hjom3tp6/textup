# textup

超輕量的 macOS 翻譯／潤稿小工具：按快捷鍵 → 跳出視窗 → 貼上就翻譯 → Enter 貼回原本的 app。
走 **Claude Agent SDK + 你的 Claude 訂閱**（用 `claude` CLI 的登入），不用 API key。

參考 [text-enhancer](https://github.com/hjom3tp6/text-enhancer)，但追求更快、入口更淺：

| | text-enhancer | textup |
|---|---|---|
| UI | Electron + React | 原生 AppKit（單一 Swift binary，~300KB） |
| 暖機 | 打開視窗時才 `startup()` | 常駐一個 `prewarm()` spare，用完立刻補下一個 |
| 入口 | 快捷鍵 → 打字 → Enter → 自動貼上 | 同上；**有選取文字時直接帶入並開始翻譯**；也可 `open "textup://?text=..."` |
| 結果 | toast 後直接貼上 | 串流顯示在視窗，Enter 貼上 / ⌘↵ 複製 |
| 設定 | GUI + `config.json` | 設定視窗，或直接改純文字 `~/.config/textup/config` + `modes/*.md` |

實測（Sonnet 5.6、effort low，19 句測試集跑 3 輪）：完整結果中位數約 **0.8s**（p90 1.0s）；冷啟動約 1.0–1.5s。正確率 54/57，沒過的 3 次都是單字 `deploy` 保留原文。Haiku 速度差不多，但只有約 85% 正確。

## 需求

- macOS 14+（Apple Silicon）
- Claude Code CLI 已安裝並登入（`claude` → `/login`，用 Claude 訂閱）
- Node.js（自動找 `/opt/homebrew/bin/node`、fnm default 等）
- Xcode Command Line Tools（`swiftc`）

## 安裝

```bash
git clone https://github.com/hjom3tp6/textup.git && cd textup && claude "/setup"
```

Claude 會檢查環境、問你要用的快捷鍵、裝好並陪你試一次。第一次進資料夾時 Claude Code 會問要不要信任，預設停在「No, exit」，要往下選 **Yes, I trust this folder**。

不想用引導就自己裝：

```bash
./scripts/doctor.sh      # 檢查缺什麼
make -j3 install         # build → ~/Applications/TextUp.app → 啟動，並把 CLI 連到 ~/.local/bin/textup
make uninstall           # 移除（保留 ~/.config/textup）
```

找不到 `textup` 指令時，把 `export PATH="$HOME/.local/bin:$PATH"` 加進 `~/.zprofile`。

自己裝的話，第一次啟動後：

1. **Accessibility**：System Settings → Privacy & Security → Accessibility 允許 TextUp（抓選取文字、貼回原 app 用；只打字 + 複製的話不需要）。
   簽章的 designated requirement 綁 bundle id（不是 cdhash），授權一次後 rebuild 應該不用重給；若失效，把 TextUp 從清單移除再加回去。
   沒權限時按快捷鍵，視窗底部會提示。
2. 開機自動啟動：menu bar 圖示 → **Launch at Login**。

## 用法

| 按鍵 | 動作 |
|---|---|
| `option+space`（可改） | 開／關視窗。有選取文字會直接帶入並翻譯 |
| `⌘V` | 貼上文字就直接翻譯，不用按 Enter |
| `↵` | 打字後執行；結果出來後再按一次 = 貼回原 app（取代選取） |
| `⌘↵` | 複製結果並關閉 |
| 翻譯中按 `↵` / `⌘↵` | 排隊：完成後自動貼上／複製（底部會顯示，`esc` 取消） |
| `↑`（輸入框是空的） | 叫回上一筆原文和結果 |
| `⌘R` | 重新翻譯。同樣的文字、模式、模型再翻一次時會直接顯示上次結果，用這個強制重跑 |
| `⇧↵` | 換行 |
| `⇥` / `⇧⇥` / `⌘1…9` / 點模式名稱 | 切換模式（已有結果會直接重跑） |
| `esc` | 關閉 |
| `⌘+` / `⌘-` | 放大／縮小字級（這次開 app 期間有效） |
| `⌘0` | 字級恢復預設，視窗大小恢復自動 |
| 拖曳視窗邊緣 | 調整大小（長文用）：拉過之後輸出區會填滿視窗，關掉再開也會保留這個大小，直到按 `⌘0` 或重開 app |

沒登入 Claude 或登入過期時，視窗會出現 **登入 Claude** 按鈕（或按 `↵`）：在瀏覽器登入後，視窗會自動回來把剛才的文字翻完。

視窗會依文字自動調整：短句（原文和譯文估計都在一行內）寬 440，一般用 `width`，原文超過 8 行時寬 860；高度跟著內容長，最多到螢幕可用高度的 78%。寬度只在開始翻譯時決定，串流途中不變；長文停在開頭，不會自動捲到底。

抓選取文字的順序：Accessibility 直接讀（原生 app、Chrome）→ 同一個 app 8 秒內「選取即複製」寫進剪貼簿的內容（Claude Code、tmux 等 TUI 自己處理選取的情況）→ 模擬 ⌘C（最多等 0.35s，之後還原剪貼簿）。

URL scheme（給 Raycast / shell / 其他工具用）：

```bash
open "textup://?text=hello%20world"          # 預設模式
open "textup://correct?text=..."             # 指定模式
```

## CLI

`textup` 放在 app bundle 裡（`TextUp.app/Contents/Helpers/textup`），`make install` 會 symlink 到 `~/.local/bin/textup`。
控制類指令透過 unix socket（`~/Library/Application Support/textup/textup.sock`）和執行中的 app 溝通，所以 `textup run` 會用 app 暖好的 claude 行程，一樣快；設定類指令直接改 `~/.config/textup/`，app 在跑就立刻套用。

```bash
textup run "今天天氣很好"                 # 結果串流到 stdout（app 沒開會自動啟動）
pbpaste | textup run -m correct           # 從 stdin 讀
textup run -p "Rewrite as a haiku" "..."  # 臨時指示，不用建模式
textup run --json "..."                   # {"text","ms","warm"}
textup open "hello"                       # 打開視窗並翻譯；toggle / hide 開關視窗

textup settings                           # 打開設定視窗
textup status                             # app、sidecar（spare 是否暖好）、權限、警告
textup start | stop | restart [--sidecar]
textup login                              # 在瀏覽器登入 Claude
textup login-item on|off
textup logs -f

textup config                             # 所有設定的實際值（標出哪些是預設）
textup config set model claude-sonnet-5-6 # 會驗證值、保留檔案裡的註解
textup config unset model
textup config edit | check | reload | path

textup mode                               # 列出模式，* = 預設
textup mode add polite-en "Rewrite the text as a short, polite English message."
textup mode default polite-en
textup mode edit | show | rm | enable | disable NAME
```

`--json` 適用 status / config / mode ls / run / version。`textup status` 在 app 沒執行時 exit 3。

## 設定

menu bar 圖示 → **Settings…**，或再打開一次 TextUp：

- **模式**：拖曳排序（第一個是預設）、開關、新增、刪除、編輯提示詞（自動儲存），內建模式可以還原
- **一般**：Claude 帳號狀態和登入、快捷鍵、模型、Enter 要貼上或複製、帶入選取文字、字級、開機自動啟動

也可以在這個資料夾打開 `claude`，直接說要改什麼。三種方式（視窗、CLI、Claude）改的都是下面的檔案，會互相同步。

### 設定檔

`~/.config/textup/config`（有 `$XDG_CONFIG_HOME` 就用它）。第一次啟動會寫入預設值，之後不會覆蓋。
格式同 ghostty：`key = value`，`#` 開頭的整行是註解（不支援行尾註解，`#` 後面會被當成值）。存檔後下次按快捷鍵自動套用，或用 `textup config set` 改。

```ini
hotkey = option+space
# 也可換 claude-haiku-5-5（一樣快但較不穩）/ claude-opus-5-5
model = claude-sonnet-5-6
effort = low
# 常駐暖好的 claude 行程（~165MB）
prewarm = true
grab-selection = true
# paste | copy
on-accept = paste
# 對應 modes/<name>.md，第一個是預設
modes = translate, correct
font-size = 14
# 一般長度的視窗寬度（短句自動變窄、長文自動變寬）
width = 680
# claude = ~/.local/bin/claude
# node = /opt/homebrew/bin/node
```

模式就是 `~/.config/textup/modes/<name>.md`，內容是給 Claude 的指示。新增一個檔案、加進 `modes =` 就多一個模式，例如 `modes/polite-en.md`：

```markdown
Rewrite the text as a short, polite English message to a colleague.
```

## 架構

```
TextUp.app (Swift/AppKit)                      sidecar (Node, Agent SDK)
├─ Carbon 全域快捷鍵                            ├─ prewarm() 一個 spare claude 行程
├─ 非啟用的 NSPanel（原 app 保持在前景）  ⇄ JSON ├─ claim() → 串流 text_delta
├─ AX / ⌘C 抓選取、⌘V 貼回                lines  ├─ message_stop 就回 done（不等 CLI 收尾）
└─ 讀 ~/.config/textup                          └─ 用完立刻 park 下一個 spare
        ⇅ unix socket (JSON lines)
textup CLI（run / open / status / config / mode …）
```

- `Sources/App/` — Swift app（`Panel.swift` UI、`Settings.swift` 設定視窗、`Bridge.swift` sidecar 通訊、`ControlServer.swift` CLI 用的 socket、`System.swift` 選取/貼上）
- `Sources/CLI/` — `textup` CLI
- `Sources/Shared/` — app 和 CLI 共用（`Config.swift`、`ConfigFile.swift` 寫入設定、`Hotkey.swift`、`IPC.swift` socket 協定）
- `sidecar/index.mjs` — Agent SDK：`tools: []`、`settingSources: []`、`strictMcpConfig`、`persistSession: false`、thinking 關閉，純文字進出
- `defaults/` — 第一次啟動寫到 `~/.config/textup/` 的預設檔
- Log：`~/Library/Logs/textup.log`（menu bar → Show Log）

npm 安裝時用 `--omit=optional` 跳過 SDK 內建的 400MB claude binary，直接用你裝好的 `claude`；app 大小約 70MB（大多是 node_modules）。

## License

MIT
