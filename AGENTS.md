# textup

macOS 翻譯小工具：Swift/AppKit menu bar app + Node sidecar（Claude Agent SDK，走 Claude 訂閱）。說明看 README.md。

## 指令

- `make build` — 編 `build/TextUp.app`（swiftc，不用 Xcode project）
- `make install` — 裝到 `~/Applications/TextUp.app` 並重啟，CLI symlink 到 `~/.local/bin/textup`
- 第一次安裝的引導：`.claude/hooks/first-run.sh`（沒裝過才提示）→ `/setup`（`.claude/skills/setup/SKILL.md`）→ `scripts/doctor.sh`。改安裝步驟或需求時一起改；`doctor.sh` 找 node 的清單要和 `Bridge.findNode` 一致
- 改 prompt / mode / model 後跑 `python3 scripts/eval/grade.py scripts/eval/cases.json 3`，比較通過率和 p50/p90
- 測整條路徑（app → sidecar）：`textup run "..."`、`textup status`；socket 協定寫在 `Sources/Shared/IPC.swift` 開頭
- 測 sidecar：直接 `node sidecar/index.mjs`，stdin 一行一個 JSON（協定寫在檔案開頭）
- 登入走 `claude auth login` / `claude auth status`（sidecar 執行），不讀也不存 token，登入網址不寫進 log
- 測登入流程：`claude =` 設成一個假的 script，不要登出自己的帳號
- 測設定視窗：`textup settings`
- 測 UI：`open "textup://?text=..."` 打開視窗並翻譯，再 `screencapture` 看畫面

## 原則

- 速度優先：任何改動都要量「Enter → 第一個字」和「→ done」，看 `~/Library/Logs/textup.log` 的 `run N: ok XXXms`。
- 不要在 run 進行中 spawn 新 spare（會搶 CPU 拖慢串流）；不要用 `for await` 收尾（會等 CLI 結束 ~1s）。
- mode 指示放在 user message 的 `<instructions>`（放 system prompt 方向判斷較不穩）。
- 設定只有純文字 `~/.config/textup/config` + `modes/*.md`，設定視窗（`Sources/App/Settings.swift`）和 CLI（`textup config` / `textup mode`）都透過 `ConfigFile` 改這些檔案，不另存狀態。設定視窗只放常用的，進階的（node、claude、prewarm、effort、width）留在文字檔。新增設定 key 時同步更新 `Config.keys`、`set`、`value`。
- 控制 app 的功能都走 CLI → socket → `AppDelegate.handle`；新增指令要同時改 `IPC.swift` 的協定說明。
- codesign 用 `--requirements '=designated => identifier "dev.markcui.textup"'`，讓 Accessibility 授權跨 rebuild 保留，不要拿掉。
- claude CLI 會在 prompt 前後自動附加使用者 email 和 `# Environment` 區塊（訂閱模式拿不掉），system prompt 要明確叫模型忽略、不要複述。
