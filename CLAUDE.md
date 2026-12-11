# CLAUDE.md

給之後接手這個 repo 的 Claude session。完整的接手指南、使用者背景與所有限制在 AGENTS.md，**必讀**：

@AGENTS.md

## 溝通

- 一律用**繁體中文（台灣用語）**回覆；App 介面文字也是繁體中文。
- Commit 訊息用英文（見 AGENTS.md「Commit 慣例」）。

## 開工與收工

1. 開工前先讀 [`HANDOFF.md`](HANDOFF.md)（目前進度與下一步），再讀 AGENTS.md 列的 `docs/`。
2. 每個階段完成（合併、發佈、一批功能做完）就更新 `HANDOFF.md`：做了什麼、build 號、使用者要測什麼、下一步。
3. 階段完成時，回報**大概用了多少 context**（例如「約 60%」），並建議要不要開新 session；要換的話先把進度寫進 HANDOFF.md，再用一行說明下個 session 該用什麼模型、接著做什麼。

## 打包與發佈（沒有 Mac）

- 使用者只有 Windows，iOS 一律由 **GitHub Actions（macOS runner）打包未簽名 IPA**，使用者在手機上用 **Feather**（Flarestore 憑證）簽名安裝。
- **不用** EAS Build、App Store、TestFlight。
- 使用者所有 iOS App 的 Feather 私人來源 repo 是 `mrhaibaoseal-lang/feather-source`。
- **這個 repo 目前的實際做法**：`.github/workflows/build-ipa.yml` 把 IPA、`source.json`、`icon.png` 上傳到**本 repo** 的 Release `poc-latest`，使用者 Feather 裡加的來源是
  `https://github.com/mrhaibaoseal-lang/wake-up/releases/download/poc-latest/source.json`。
  還沒改成呼叫 feather-source；要改的話先跟使用者確認，因為手機上的來源網址會變。
- workflow 分三個 job：
  - `test`：iOS 模擬器跑單元測試（`Tests/`，target `WakeUpTests`）。
  - `build`：打包未簽名 IPA，上傳成 Actions artifact。
  - `publish`：**只有 `main`** 才執行，而且要 `test`、`build` 都通過，才覆蓋 Feather 來源。
- 開發分支（`claude/**`）push 只會測試＋打包當檢查，**不會**覆蓋 Feather。要讓使用者手機拿到新版，就要合併進 `main`。
  （以前任何分支都會覆蓋同一個來源，所以 main 的 build 44–48 蓋掉了分支上的出門判斷。）
- 版本號 `1.0.<run_number>`；合併後確認 `source.json` 的 `version` 變成新的號碼。

## 不能改壞的區域

改到下面這些檔案或函式時，**只能合併或修 bug，不能改變行為**；任何行為變更（包括門檻、距離、秒數）先問使用者。

### 出門判斷（早晨階段：掃碼後到出門）

- `App/Morning.swift`：`LocationService`、`AltitudeService`、`HomeCheck`、`MorningController`
- `App/MorningView.swift`：`MorningCard`、`MorningSettingsView`
- 它在其他檔案的部分：
  - `App/AppModel.swift`：`locked`／`showArmedOverlay`、`performArm`（早晨階段中拒絕上膛）、refresh 迴圈裡的 `MorningController.shared.tick()`、`verifySuccess` 裡的 `morningRing` 分支、`lateDeparture`、設定家的位置
  - `Shared/Shared.swift`：`MorningSession`、`PoCState` 的早晨欄位與容錯解碼、`departure(after:)`、`finishMorningRing`、`MorningHooks`
  - `Shared/AlarmSupport.swift`：`StopAlarmIntent` 透過 `MorningHooks.canRingNow` 確認在家才重響
  - `App/TerminationGuard.swift`、`App/WakeIntents.swift`、`App/WakeUpApp.swift`（設定 `MorningHooks.canRingNow`）
  - `App/ContentView.swift`：分頁列與 `ArmedView` 蓋版用 `showArmedOverlay`（不是 `locked`）、鬧鐘頁的早晨卡片與出門時間、清醒確認到了自動切回鬧鐘頁
  - `project.yml`：`NSLocationWhenInUseUsageDescription`、`NSLocationAlwaysAndWhenInUseUsageDescription`、`UIBackgroundModes: [audio, location]`
- 硬性規則：**絕對不能在樓下或路上全力響鈴**，不確定就不響；全力響鈴一律由 App 確認在家後才排，不預排。

### 鬧鐘強度（超大聲、不能調小聲、關不掉）

- `Shared/AlarmSupport.swift`：`StopAlarmIntent`、`GoScanIntent`、`AlarmController.scheduleSequence`、`disarm`、`cancelAll`
- `App/KeepAlive.swift`：無聲保活、App 警報聲、震動
- `App/ArmedView.swift`：`VolumeForcer`（音量拉滿）、響鈴畫面
- `App/TerminationGuard.swift`
- `Shared/Shared.swift`：`Phase`、`missionPending`
- 規則見 AGENTS.md「絕對不要做的事」：不要重開密集保底鬧鐘、不要拿掉上膛中鎖住設定與重置。

## 測試

- `Tests/WakeUpTests.swift`：`HomeCheck.evaluate`、`PoCState` 舊資料解碼、`departure(after:)`、`AppModel.nextOccurrence`、`Phase.missionPending`。
- 沒有 Mac 不能在本機跑；push 後看 CI 的 `test` job。改到上面的邏輯時，測試要跟著維持或補上。
- 實機行為（AlarmKit、定位、引導使用模式）只能請使用者在手機上測，清單在 `docs/SETTINGS.md`。
