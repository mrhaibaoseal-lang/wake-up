import SwiftUI
import AlarmKit
import Observation
import CoreLocation

@MainActor
@Observable
final class AppModel {
    var state = Store.load()
    var alarms: [Alarm] = []
    var authState = "未知"
    var lastUID = "—"
    var scanning = false
    var showQRScanner = false
    /// 最近一次解鎖失敗的原因，顯示在響鈴畫面上（成功或重新開始掃描時清掉）
    var unlockError: String?
    @ObservationIgnored private var scanStartedAt: Date?
    @ObservationIgnored private var nfcCancelledByUser = false

    /// 這個方式現在能不能用來解鎖
    func canUnlock(with method: UnlockMethod) -> Bool {
        switch method {
        case .qr: return state.qrToken != nil
        case .nfc: return !state.nfcWhitelist.isEmpty
        }
    }
    var showQRCode = false
    /// 上膛沒成功的原因：一定要跳出來，不能讓人以為設好了就去睡
    var armProblem: String?

    /// 上膛中（任務未完成）或早晨階段中鎖住設定與重置，避免半夢半醒的自己關掉
    var locked: Bool { state.phase.missionPending || state.morning != nil }
    /// 上膛／響鈴畫面蓋住整個 App（早晨階段沒在響時不蓋）
    var showArmedOverlay: Bool { state.phase.missionPending }
    var homeSetupBusy = false
    var homeSetupMessage: String?
    var guidedAccessOn = UIAccessibility.isGuidedAccessEnabled

    func generateGuidedPasscode() -> String {
        // 引導使用模式密碼是 4 位數；避開 0000、1234 這類好猜的
        var code = ""
        repeat {
            code = String(format: "%04d", Int.random(in: 0...9_999))
        } while Set(code).count < 3 || "0123456789 9876543210".contains(code)
        state = Store.update { $0.guidedPasscode = code }
        Log.write("🔐 產生新的引導模式密碼")
        return code
    }

    @ObservationIgnored private var registerMode = false
    @ObservationIgnored private let scanner = NFCScanner()
    @ObservationIgnored private var observer: Task<Void, Never>?
    @ObservationIgnored private var pendingWatcher: Task<Void, Never>?
    @ObservationIgnored private var signalWatcher: Task<Void, Never>?
    @ObservationIgnored private var refresher: Task<Void, Never>?
    @ObservationIgnored private var alertingSince: [UUID: Date] = [:]
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var noAlarmSince: Date?
    @ObservationIgnored private var watchdogPausedUntil = Date.distantPast
    var keepAliveRunning = false

    // 天氣
    var weather: WeatherReport? = WeatherService.loadCached()
    var weatherLoading = false
    var weatherError: String?
    @ObservationIgnored private let locationOnce = LocationOnce()

    init() {
        startRefresher()
    }

    var appGroupText: String {
        if let group = AppGroup.resolved { return "✅ \(group.id)" }
        return "❌ 無（改用 App 私有目錄）"
    }

    var profileText: String {
        guard let date = ProvisioningInfo.expirationDate else { return "讀不到 profile" }
        let days = Calendar.current.dateComponents([.day], from: Date(), to: date).day ?? 0
        return "剩 \(days) 天（\(date.formatted(date: .numeric, time: .omitted))）"
    }

    var profileWarning: Bool {
        guard let date = ProvisioningInfo.expirationDate else { return false }
        return date.timeIntervalSinceNow < 14 * 86_400
    }

    // MARK: 生命週期

    func refresh() {
        state = Store.load()
        alarms = (try? AlarmManager.shared.alarms) ?? []
        authState = "\(AlarmManager.shared.authorizationState)"
        syncWidgetInfo()
    }

    /// 小工具讀不到鬧鐘權限和憑證檔，App 把結果存進 state 給它看（有變才寫，避免一直刷新小工具）
    private func syncWidgetInfo() {
        let authorized = AlarmManager.shared.authorizationState == .authorized
        let expiry = ProvisioningInfo.expirationDate
        let expiryChanged: Bool = {
            switch (state.profileExpiration, expiry) {
            case (nil, nil): return false
            case let (a?, b?): return abs(a.timeIntervalSince(b)) > 1
            default: return true
            }
        }()
        guard state.alarmAuthorized != authorized || expiryChanged else { return }
        state = Store.update {
            $0.alarmAuthorized = authorized
            $0.profileExpiration = expiry
        }
    }

    func onActive() {
        refresh()
        startObserving()
        Log.write("👀 進前景 phase=\(state.phase.rawValue) 系統內鬧鐘\(AlarmController.summary(alarms))")
        // 緩衝中打開 App 就直接開掃描
        if state.phase == .buffer && !state.pendingScan {
            beginUnlock()
        }
        checkPendingScan()
        startPendingWatchers()
        BedtimeReminder.reschedule()
        Task { await UnlockSignal.flush() }  // 補送上次沒送出去的起床訊號
        // 起床後打開 App：天氣超過 30 分鐘就更新
        if !locked, (weather?.fetchedAt.timeIntervalSinceNow ?? -.infinity) < -1800 {
            updateWeather(reason: "打開 App")
        }
    }

    // MARK: 天氣

    func updateWeather(reason: String, minInterval: TimeInterval = 60) {
        guard state.weatherLatitude != nil, !weatherLoading else { return }
        weatherLoading = true
        Task {
            if let report = await WeatherService.refresh(reason: reason, minInterval: minInterval) {
                state = Store.load()   // 氣象署鄉鎮可能剛找到
                weather = report
                weatherError = nil
            } else {
                // 跳過（剛抓過）或失敗：改用快取（上膛時在背景抓的也會在這裡讀到）
                weather = WeatherService.loadCached() ?? weather
                if reason == "手動" { weatherError = "沒有更新成功，顯示的是上次的資料" }
            }
            weatherLoading = false
        }
    }

    /// 用目前位置當天氣位置（只抓一次）
    func setWeatherLocationFromGPS() {
        guard !weatherLoading else { return }
        weatherLoading = true
        weatherError = nil
        Task {
            do {
                let location = try await locationOnce.request()
                let lat = (location.coordinate.latitude * 100).rounded() / 100
                let lon = (location.coordinate.longitude * 100).rounded() / 100
                state = Store.update {
                    $0.weatherLatitude = lat
                    $0.weatherLongitude = lon
                    $0.cwaDataset = nil   // 位置換了，氣象署鄉鎮要重新找
                    $0.cwaCounty = nil
                    $0.cwaTown = nil
                }
                Log.write("📍 天氣位置已設定")
                weatherLoading = false
                updateWeather(reason: "設定位置", minInterval: 0)
            } catch {
                weatherError = error.localizedDescription
                Log.write("⚠️ 定位失敗：\(error.localizedDescription)")
                weatherLoading = false
            }
        }
    }

    func setHeatTolerance(_ value: HeatTolerance) {
        state = Store.update { $0.heatTolerance = value }
    }

    // MARK: 睡前提醒

    var bedtimeDate: Date {
        Calendar.current.date(bySettingHour: state.bedtimeMinutes / 60, minute: state.bedtimeMinutes % 60,
                              second: 0, of: Date()) ?? Date()
    }

    func setBedtimeReminder(on: Bool) {
        state = Store.update { $0.bedtimeReminderOn = on }
        BedtimeReminder.reschedule()
    }

    func setBedtime(_ date: Date) {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        let minutes = (parts.hour ?? 23) * 60 + (parts.minute ?? 30)
        guard minutes != state.bedtimeMinutes else { return }
        state = Store.update { $0.bedtimeMinutes = minutes }
        BedtimeReminder.reschedule()
    }

    // MARK: 刷新：響了 N 秒還沒解除，就取消它、1 秒後換一顆新的（新的才有聲音）

    private func startRefresher() {
        guard refresher == nil else { return }
        refresher = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                await self.refreshTick()
            }
        }
    }

    private func refreshTick() async {
        var latest = Store.load()

        // 緩衝時間到還沒掃到（掃描器一直開著、或按了去掃描卻沒打開 App）：恢復響鈴
        if latest.bufferExpired() {
            latest = Store.update { if $0.bufferExpired() { $0.phase = .armed } }
            Log.write("⏱️ 掃描緩衝到了還沒掃到 → 恢復響鈴")
        }

        // 上膛期間與早晨階段保持 App 活著，結束後就停
        if latest.phase.missionPending || latest.morning != nil { KeepAlive.shared.start() } else { KeepAlive.shared.stop() }
        keepAliveRunning = KeepAlive.shared.running

        // 時間到了還沒掃碼：App 自己播警報聲。掃描緩衝中（phase = buffer）暫停。
        let due = latest.alarmDate.map { $0 <= Date() } ?? false
        let sirenOn = latest.sirenEnabled && latest.phase == .armed && due
        KeepAlive.shared.setSiren(sirenOn)
        if sirenOn { VolumeForcer.setMax() }

        let guided = UIAccessibility.isGuidedAccessEnabled
        if guided != guidedAccessOn {
            guidedAccessOn = guided
            Log.write(guided ? "🔒 引導使用模式：開" : "🔓 引導使用模式：關")
        }
        if state.phase != latest.phase {
            state = latest
            // 用捷徑上膛時可能正開著 QR 圖片，它會蓋在響鈴畫面上面
            if latest.phase.missionPending { showQRCode = false }
        }

        // 早晨階段：清醒確認、出門時間、離家偵測
        if latest.morning != nil || state.morning != nil {
            await MorningController.shared.tick()
            let after = Store.load()
            if after.lastUpdated != state.lastUpdated { state = after }
        }

        // 鬧鐘前 30 分鐘抓一次最新天氣（整晚背景保活中，網路可用）
        if latest.phase.missionPending, let alarm = latest.alarmDate {
            let preAlarm = alarm.addingTimeInterval(-1800)
            if Date() >= preAlarm, (weather?.fetchedAt ?? .distantPast) < preAlarm {
                updateWeather(reason: "鬧鐘前")
            }
        }

        await checkAlarmExists()

        // 掃描中不換新的（響鈴畫面會蓋住相機）；但 App 在背景時沒有人在掃，照樣要換
        let scannerInUse = (showQRScanner || scanning) && UIApplication.shared.applicationState != .background
        guard latest.phase.missionPending, latest.refreshSeconds > 0,
              !scannerInUse, !refreshing else {
            alertingSince.removeAll()
            return
        }
        let list = (try? AlarmManager.shared.alarms) ?? []
        let now = Date()
        var current: [UUID: Date] = [:]
        for alarm in list where AlarmController.isAlerting(alarm) {
            current[alarm.id] = alertingSince[alarm.id] ?? now
        }
        alertingSince = current
        guard let oldest = current.values.min(),
              now.timeIntervalSince(oldest) >= Double(latest.refreshSeconds) else { return }

        // 早晨階段的響鈴：換新的之前也要確定在家
        if latest.morning?.ringing == true && !MorningController.shared.isHomeNow() {
            alertingSince.removeAll()
            return
        }
        refreshing = true
        alertingSince.removeAll()
        Log.write("🔄 響了 \(latest.refreshSeconds)s 還沒解除 → 換一顆新的")
        await AlarmController.scheduleSequence(startIn: 1, reason: "刷新")
        refreshing = false
    }

    /// 上膛中系統裡一定要有一顆鬧鐘；不見了就補排（響鈴前補在原本時間，響鈴後馬上補）
    private func checkAlarmExists() async {
        let latest = Store.load()
        // 讀不到清單時不能當成沒有，不然會越補越多
        guard latest.phase.missionPending, let list = try? AlarmManager.shared.alarms, list.isEmpty else {
            noAlarmSince = nil
            return
        }
        let now = Date()
        let since = noAlarmSince ?? now
        noAlarmSince = since
        guard now >= watchdogPausedUntil,
              let delay = AlarmWatchdog.delay(state: latest, emptyFor: now.timeIntervalSince(since), now: now) else { return }
        noAlarmSince = nil
        Log.write("🛟 上膛中但系統裡沒有鬧鐘 → 補排（+\(Int(delay))s）")
        if await !AlarmController.scheduleSequence(startIn: delay, reason: "補排") {
            watchdogPausedUntil = Date().addingTimeInterval(30)
        }
    }

    func onInactive() {
        pendingWatcher?.cancel()
        pendingWatcher = nil
    }

    /// 「去掃描」可能在 App 已經開著、或比 App 打開更晚才執行完，所以要持續檢查
    private func startPendingWatchers() {
        if signalWatcher == nil {
            CrossProcess.observePendingScan()
            signalWatcher = Task {
                for await _ in NotificationCenter.default.notifications(named: .wakePendingScan) {
                    self.checkPendingScan()
                }
            }
        }
        pendingWatcher?.cancel()
        pendingWatcher = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self.checkPendingScan()
            }
        }
    }

    private func checkPendingScan() {
        let latest = Store.load()
        guard latest.pendingScan else { return }
        state = Store.update { $0.pendingScan = false }
        Log.write("📷 收到去掃描，開啟掃描")
        beginUnlock()
    }

    private func startObserving() {
        guard observer == nil else { return }
        observer = Task {
            var lastAlerting = -1
            for await list in AlarmManager.shared.alarmUpdates {
                self.alarms = list
                // 只在「響鈴中」數量改變時記錄，避免排幾百顆時記錄爆量
                let alerting = list.filter(AlarmController.isAlerting).count
                if alerting != lastAlerting {
                    lastAlerting = alerting
                    Log.write("📡 \(AlarmController.summary(list))")
                }
            }
        }
    }

    func binding<T>(_ keyPath: WritableKeyPath<PoCState, T>) -> Binding<T> {
        Binding(
            get: { self.state[keyPath: keyPath] },
            set: { value in self.state = Store.update { $0[keyPath: keyPath] = value } }
        )
    }

    // MARK: 上膛 / 重置

    func arm(after seconds: TimeInterval) {
        Task {
            let outcome = await Self.performArm(after: seconds, source: "App")
            // 連按兩下時第二下會是 alreadyArmed，不用跳錯誤
            armProblem = outcome == .alreadyArmed ? nil : outcome.problem
            refresh()
        }
    }

    enum ArmOutcome {
        case armed, alreadyArmed, morning, noPermission, noUnlock, failed

        var problem: String? {
            switch self {
            case .armed: return nil
            case .alreadyArmed: return "鬧鐘進行中，不能改時間"
            case .morning: return "早晨階段進行中，出門後才能上膛"
            case .noPermission: return "鬧鐘權限沒開，請到 設定 > 起床 允許"
            case .noUnlock: return "還沒設定 QR Code 或 NFC 卡片，響了會關不掉"
            case .failed: return "系統沒有接受這個鬧鐘，請再按一次上膛"
            }
        }
    }

    /// 上膛本體：App 按鈕與捷徑／Siri 共用。沒有真的排進系統就不算上膛。
    static func performArm(after seconds: TimeInterval, source: String) async -> ArmOutcome {
        let fire = Date().addingTimeInterval(seconds)
        MorningController.shared.endIfExpired()
        guard Store.load().canUnlock else { return .noUnlock }
        guard await AlarmController.ensureAuthorized() else { return .noPermission }
        NotificationBurst.requestAuthorization()
        var refused: ArmOutcome?
        let armed = Store.update {
            if $0.phase.missionPending { refused = .alreadyArmed; return }
            if $0.morning != nil { refused = .morning; return }
            $0.armedAt = Date()
            $0.phase = .armed
            $0.rearmCount = 0
            $0.pendingScan = false
            $0.bufferUntil = nil
            $0.alarmDate = fire
            $0.departAt = $0.departure(after: fire)
        }
        if let refused {
            Log.write("⛔️ 不能上膛（\(source)）：\(refused.problem ?? "")")
            return refused
        }
        Log.write("🎯 上膛（\(source)）出門時間 \(armed.departAt.map { MorningController.clock.string(from: $0) } ?? "—")")
        let scheduled = await AlarmController.scheduleSequence(startIn: max(1, fire.timeIntervalSinceNow), reason: "上膛")
        // 狀態沒存進去的話，響了按停止就不會重響，一樣算失敗
        let saved = Store.load().alarmDate.map { abs($0.timeIntervalSince(fire)) < 1 } ?? false
        guard scheduled, saved else {
            Store.update { $0.phase = .idle }
            AlarmController.disarm(reason: "上膛失敗")
            Log.write("❌ 上膛失敗，已退回未上膛")
            return .failed
        }
        Task { await WeatherService.refresh(reason: "上膛") }
        SleepStore.startNight(armedAt: Date(), alarmAt: fire)
        await BedtimeReminder.rescheduleNow()
        return .armed
    }

    /// 下一個符合「時:分」的時間（至少 5 秒後）
    static func nextOccurrence(of time: Date) -> Date {
        let calendar = Calendar.current
        let parts = calendar.dateComponents([.hour, .minute], from: time)
        return calendar.nextDate(after: Date().addingTimeInterval(5), matching: parts,
                                 matchingPolicy: .nextTime) ?? time.addingTimeInterval(86_400)
    }

    func arm(at time: Date) {
        arm(after: Self.nextOccurrence(of: time).timeIntervalSinceNow)
    }

    func resetAll() {
        guard !locked else {
            Log.write("⛔️ 上膛中不能重置")
            return
        }
        // 先改狀態，避免正在執行的 stopIntent 又重排
        state = Store.update {
            $0.phase = .idle
            $0.pendingScan = false
        }
        AlarmController.disarm(reason: "手動重置")
        SleepStore.discardPending()
        NotificationBurst.clear()
        BedtimeReminder.reschedule()  // clear() 會清掉全部通知，所以放在它後面
        refresh()
    }

    // MARK: 解鎖

    /// 開始解鎖。method 不給就用設定的方式；設定的方式不能用（例如 NFC 沒登錄卡）就自動改用另一種。
    func beginUnlock(method: UnlockMethod? = nil) {
        // NFC 視窗沒回應超過 70 秒，當作卡住、允許重來
        if scanning, let started = scanStartedAt, Date().timeIntervalSince(started) > 70 {
            Log.write("⚠️ NFC 掃描狀態卡住，重設")
            scanning = false
        }
        guard !showQRScanner, !scanning else { return }
        state = Store.load()
        var chosen = method ?? state.unlockMethod
        if !canUnlock(with: chosen) {
            let other: UnlockMethod = chosen == .qr ? .nfc : .qr
            if canUnlock(with: other) { chosen = other }
        }
        unlockError = nil
        if state.phase.missionPending {
            if isBeforeAlarm {
                // 還沒到響鈴時間：只開相機／NFC，不動已排好的鬧鐘（避免誤按就提前開始響）
                Log.write("📷 鬧鐘還沒到，掃描不影響排程")
            } else {
                startScanBuffer()
            }
        }
        Log.write("🔓 開始解鎖：\(chosen == .qr ? "QR" : "NFC")")
        switch chosen {
        case .qr: showQRScanner = true
        case .nfc: startScan()
        }
    }

    /// 離預定響鈴還超過緩衝秒數：這時候掃描是提前解除，不該重排鬧鐘
    private var isBeforeAlarm: Bool {
        guard let date = state.alarmDate else { return false }
        return date.timeIntervalSinceNow > TimeInterval(state.bufferSeconds)
    }

    /// 掃描一打開就先取消全部、緩衝 bufferSeconds，免得響鈴畫面蓋住相機
    private func startScanBuffer() {
        let seconds = state.bufferSeconds
        state = Store.update {
            $0.phase = .buffer
            $0.bufferUntil = Date().addingTimeInterval(TimeInterval(seconds))
        }
        Log.write("📷 開始掃描，緩衝 \(seconds)s")
        Task {
            await AlarmController.scheduleSequence(startIn: TimeInterval(seconds), reason: "掃描緩衝 \(seconds)s 到了")
            refresh()
        }
    }

    /// 關掉相機（或 NFC 失敗）卻沒驗證成功 → 幾秒後恢復響鈴
    func scannerDismissed() {
        let latest = Store.load()
        // 只有響鈴後的掃描（緩衝中，或緩衝已到期）才需要恢復響鈴；
        // 時間到之前的掃描沒動過排程，原本的鬧鐘照常會響
        let due = latest.alarmDate.map { $0 <= Date() } ?? false
        guard latest.phase == .buffer || (latest.phase == .armed && due) else {
            if latest.phase == .armed { Log.write("📷 提前掃描沒成功，鬧鐘維持原本時間") }
            return
        }
        state = Store.update { $0.phase = .armed }
        Log.write("📷 關掉掃描但沒成功 → \(latest.rearmSeconds)s 後恢復響鈴")
        Task {
            await AlarmController.scheduleSequence(startIn: TimeInterval(latest.rearmSeconds), reason: "掃描沒成功")
            refresh()
        }
    }

    private func verifySuccess(source: String) {
        state = Store.load()
        guard state.phase.missionPending else {
            Log.write("✅ \(source) 正確（目前未上膛，只是測試）")
            return
        }
        let morningRing = state.morning?.ringing == true
        state = Store.update {
            $0.phase = .verified
            $0.pendingScan = false
            if morningRing {
                $0.finishMorningRing()
            } else {
                $0.verifiedAt = Date()
            }
        }
        if !morningRing {
            SleepStore.finishNight(verifiedAt: state.verifiedAt ?? Date(), rearmCount: state.rearmCount)
        }
        AlarmController.disarm(reason: "\(source) 驗證成功")
        NotificationBurst.clear()
        BedtimeReminder.reschedule()
        unlockError = nil
        Log.write("✅ \(source) 驗證成功，鬧鐘解除")
        // 通知都被清掉了，早晨階段的提醒要在後面重排
        if morningRing {
            MorningController.shared.ringScanned()
        } else {
            MorningController.shared.startAfterWake()
        }
        refresh()
        // 鬧鐘已經解除後才送起床訊號（只送時間、背景執行，失敗也不影響任何東西）。
        // 早晨階段的響鈴掃碼不是「起床」，不重送。
        if !morningRing {
            UnlockSignal.record(state.verifiedAt ?? Date())
        }
        updateWeather(reason: "起床", minInterval: 0)
        // 早晨階段的響鈴掃碼不重唸天氣
        if state.wakeSpeechOn && !morningRing {
            Task {
                // 等警報聲停乾淨、最新天氣抓完（最多約 5 秒，抓不到就用鬧鐘前那份）
                try? await Task.sleep(for: .seconds(1))
                for _ in 0..<20 where weatherLoading {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                speakWeather()
            }
        }
    }

    /// 唸一段很短的天氣（解鎖成功後自動、或按天氣卡上的喇叭）
    func speakWeather() {
        WakeSpeech.shared.speak(WakeSpeech.text(report: weather, untilHour: state.weatherUntilHour,
                                                tolerance: state.heatTolerance))
    }

    // MARK: QR

    func generateQRToken() {
        guard !locked else { return }
        let token = "WAKEUP-" + UUID().uuidString
        state = Store.update { $0.qrToken = token }
        Log.write("🔳 產生新的 QR Code")
    }

    func handleQR(_ payload: String) {
        showQRScanner = false
        guard let token = state.qrToken else {
            // App 資料遺失（刪掉重裝、換憑證）時，掃已經印好的那張就能恢復
            if payload.hasPrefix("WAKEUP-") {
                state = Store.update { $0.qrToken = payload }
                Log.write("♻️ 從紙本 QR Code 恢復")
            } else {
                Log.write("❌ 這不是起床 App 的 QR Code")
            }
            return
        }
        if payload == token {
            verifySuccess(source: "QR")
        } else {
            Log.write("❌ QR 內容不符")
            unlockError = "這不是你的起床 QR Code"
        }
    }

    // MARK: NFC

    func startScan(register: Bool = false) {
        registerMode = register
        nfcCancelledByUser = false
        scanning = true
        scanStartedAt = Date()
        scanner.scan { result in
            Task { @MainActor in self.handle(result) }
        }
    }

    private func handle(_ result: Result<String, Error>) {
        scanning = false
        switch result {
        case .failure(let error):
            let code = (error as NSError).code
            Log.write("NFC 失敗（code \(code)）：\(error.localizedDescription)")
            unlockError = nfcCancelledByUser ? nil : "NFC 失敗：\(error.localizedDescription)"
            nfcCancelledByUser = false
            scannerDismissed()
        case .success(let uid):
            lastUID = uid
            if registerMode {
                registerMode = false
                state = Store.update {
                    if !$0.nfcWhitelist.contains(uid) { $0.nfcWhitelist.append(uid) }
                }
                Log.write("🏷️ 登錄標籤 \(uid)")
            } else if state.nfcWhitelist.contains(uid) {
                verifySuccess(source: "NFC 標籤 \(uid)")
            } else {
                Log.write("❌ 標籤 \(uid) 不在白名單")
                unlockError = "這張卡沒有登錄過"
                scannerDismissed()
            }
        }
        refresh()
    }

    /// 引導使用模式會把系統的 NFC 視窗藏起來（但感應仍有效），所以 App 自己提供取消
    func cancelNFC() {
        guard scanning else { return }
        nfcCancelledByUser = true
        Log.write("NFC：使用者取消")
        scanner.cancel()
    }

    // MARK: 早晨階段

    @discardableResult
    func answerMorning(_ text: String) -> Bool {
        let ok = MorningController.shared.answer(text)
        refresh()
        return ok
    }

    func lateDeparture() {
        MorningController.shared.addLate()
        refresh()
    }

    func startMorningTest() {
        guard !locked else { return }
        MorningController.shared.startTest()
        refresh()
    }

    var homeReadingText: String {
        MorningController.shared.reading(state).text
    }

    /// 用目前位置設定家：最多等 20 秒，拿精度 30 公尺內的定位（拿不到就用 100 公尺內最好的）
    func setHomeFromCurrentLocation() {
        guard !locked, !homeSetupBusy else { return }
        homeSetupBusy = true
        homeSetupMessage = "定位中…"
        let service = LocationService.shared
        service.requestAuthorization()
        service.want("home", true)
        let started = Date()
        Task {
            var best: CLLocation?
            while Date().timeIntervalSince(started) < 20 {
                try? await Task.sleep(for: .seconds(1))
                if let loc = service.lastLocation, loc.timestamp > started, loc.horizontalAccuracy >= 0,
                   loc.horizontalAccuracy < (best?.horizontalAccuracy ?? .greatestFiniteMagnitude) {
                    best = loc
                }
                if let best, best.horizontalAccuracy <= 30 { break }
            }
            service.want("home", false)
            homeSetupBusy = false
            guard let best, best.horizontalAccuracy <= 100 else {
                homeSetupMessage = "定位不夠準（\(best.map { "±\(Int($0.horizontalAccuracy))m" } ?? "沒有定位")），到窗邊再試一次，並確認定位權限與「精確位置」都有開"
                return
            }
            state = Store.update {
                $0.homeLatitude = best.coordinate.latitude
                $0.homeLongitude = best.coordinate.longitude
                $0.homeAccuracy = best.horizontalAccuracy
            }
            homeSetupMessage = "已設定（精度 ±\(Int(best.horizontalAccuracy)) 公尺）"
            Log.write("🏠 設定家的位置（精度 ±\(Int(best.horizontalAccuracy))m）")
        }
    }

    func removeTag(_ uid: String) {
        guard !locked else { return }
        state = Store.update { $0.nfcWhitelist.removeAll { $0 == uid } }
    }
}
