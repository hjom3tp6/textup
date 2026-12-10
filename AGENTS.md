# fanyi

macOS 翻譯小工具：Swift/AppKit menu bar app + Node sidecar（Claude Agent SDK，走 Claude 訂閱）。說明看 README.md。

## 指令

- `make build` — 編 `build/Fanyi.app`（swiftc，不用 Xcode project）
- `make install` — 裝到 `~/Applications/Fanyi.app` 並重啟
- 測 sidecar：直接 `node sidecar/index.mjs`，stdin 一行一個 JSON（協定寫在檔案開頭）
- 測 UI：`open "fanyi://?text=..."` 打開視窗並翻譯，再 `screencapture` 看畫面

## 原則

- 速度優先：任何改動都要量「Enter → 第一個字」和「→ done」，看 `~/Library/Logs/fanyi.log` 的 `run N: ok XXXms`。
- 不要在 run 進行中 spawn 新 spare（會搶 CPU 拖慢串流）；不要用 `for await` 收尾（會等 CLI 結束 ~1s）。
- mode 指示放在 user message 的 `<instructions>`（放 system prompt 方向判斷較不穩）。
- 設定只有純文字 `~/.config/fanyi/config` + `modes/*.md`，不做 GUI 設定頁。
- codesign 用 `--requirements '=designated => identifier "dev.markcui.fanyi"'`，讓 Accessibility 授權跨 rebuild 保留，不要拿掉。
