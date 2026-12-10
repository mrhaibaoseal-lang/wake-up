# HANDOFF

完整接手指南在 [`AGENTS.md`](AGENTS.md)（必讀），開發紀錄在 `docs/HISTORY.md`。這裡只記目前進度與下一步。

## 目前進度（2026-12-11）

- **起床訊號（分支 `claude/unlock-signal`，PR 待使用者確認合併）**：解除鬧鐘後把解鎖時間送到 LazyTodo 的 Worker，讓 Muse 推今日摘要。
  - `App/UnlockSignal.swift`：`record`（驗證成功後呼叫，背景送出）、`flush`（回前景補送）、`test`（只打 `/wake/ping`）、設定頁區塊 `UnlockSignalSection`（進階頁）。
  - `AppModel.verifySuccess` 最後一行呼叫 `UnlockSignal.record`；`onActive` 補送。鬧鐘邏輯沒動。
  - Worker 端在 `mrhaibaoseal-lang/lazy-todo-ios` 的 `muse-bridge/src/wake.js`（同時開的 PR）。
- 沒有 Mac：Swift 只靠 CI 編譯驗證，實機未測。

## 下一步

1. 使用者同意後合併兩個 PR（Worker 合併會自動部署）。
2. 使用者打開 Worker 的 `/wake/setup` 換起床 token → 起床 App「進階 → 起床訊號」貼上 → 測試連線。
3. 把 Worker PR 裡的「給 Muse 的說明」貼給 Muse，讓它寫每分鐘輪詢腳本；隔天早上實測。
4. 其他功能順序見 `docs/TODO.md`。
