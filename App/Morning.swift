import Foundation
import CoreLocation
import CoreMotion
import UserNotifications
import AlarmKit

// MARK: - 定位

/// 早晨階段在背景持續定位（也順便讓 App 在背景保持執行）。
/// 只在早晨階段或設定畫面打開時才定位。
@MainActor
final class LocationService: NSObject, CLLocationManagerDelegate {
    static let shared = LocationService()

    private let manager = CLLocationManager()
    private(set) var lastLocation: CLLocation?
    private var reasons = Set<String>()
    private var tracking = false
    private var background = false
    private var backgroundSession: CLBackgroundActivitySession?
    private var askAlwaysNext = false
    private var lastErrorLog = Date.distantPast

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.activityType = .other
    }

    var status: CLAuthorizationStatus { manager.authorizationStatus }
    var reducedAccuracy: Bool { manager.accuracyAuthorization == .reducedAccuracy }
    var isAlways: Bool { status == .authorizedAlways }

    var statusText: String {
        switch status {
        case .authorizedAlways: return "永遠"
        case .authorizedWhenInUse: return "使用 App 期間"
        case .denied: return "已拒絕"
        case .restricted: return "受限制"
        case .notDetermined: return "尚未詢問"
        @unknown default: return "未知"
        }
    }

    /// 先要「使用期間」，拿到後再要「永遠」
    func requestAuthorization() {
        switch status {
        case .notDetermined:
            askAlwaysNext = true
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            manager.requestAlwaysAuthorization()
        default:
            break
        }
    }

    /// reason：morning（背景也要）、ui、home
    func want(_ reason: String, _ on: Bool) {
        if on { reasons.insert(reason) } else { reasons.remove(reason) }
        apply()
    }

    private func apply() {
        guard !reasons.isEmpty else {
            if tracking {
                manager.stopUpdatingLocation()
                tracking = false
                Log.write("📍 停止定位")
            }
            setBackground(false)
            return
        }
        setBackground(reasons.contains("morning"))
        if !tracking {
            requestAuthorization()
            manager.startUpdatingLocation()
            tracking = true
            Log.write("📍 開始定位（權限：\(statusText)\(reducedAccuracy ? "，⚠️ 精確位置被關掉" : "")）")
        }
    }

    private func setBackground(_ on: Bool) {
        guard on != background else { return }
        background = on
        manager.allowsBackgroundLocationUpdates = on
        manager.showsBackgroundLocationIndicator = on
        if on {
            backgroundSession = CLBackgroundActivitySession()
        } else {
            backgroundSession?.invalidate()
            backgroundSession = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        MainActor.assumeIsolated {
            self.lastLocation = location
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            guard Date().timeIntervalSince(self.lastErrorLog) > 60 else { return }
            self.lastErrorLog = Date()
            Log.write("📍 定位錯誤：\(error.localizedDescription)")
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            Log.write("📍 定位權限：\(self.statusText)\(self.reducedAccuracy ? "（精確位置關閉）" : "")")
            if self.status == .authorizedWhenInUse && self.askAlwaysNext {
                self.askAlwaysNext = false
                self.manager.requestAlwaysAuthorization()
            }
        }
    }
}

// MARK: - 氣壓計（偵測下樓）

@MainActor
final class AltitudeService {
    static let shared = AltitudeService()

    private let altimeter = CMAltimeter()
    private var reasons = Set<String>()
    private var running = false
    private(set) var pressure: Double?   // kPa
    private(set) var pressureAt: Date?

    var available: Bool { CMAltimeter.isRelativeAltitudeAvailable() }
    /// 「動作與健身」權限：沒有就讀不到樓層，早晨階段一律不響
    var authorized: Bool { CMAltimeter.authorizationStatus() == .authorized }

    /// 2 分鐘內的讀數才算數
    var freshPressure: Double? {
        guard let pressure, let pressureAt, Date().timeIntervalSince(pressureAt) < 120 else { return nil }
        return pressure
    }

    func want(_ reason: String, _ on: Bool) {
        if on { reasons.insert(reason) } else { reasons.remove(reason) }
        if reasons.isEmpty {
            guard running else { return }
            altimeter.stopRelativeAltitudeUpdates()
            running = false
        } else {
            guard !running, available else { return }
            running = true
            altimeter.startRelativeAltitudeUpdates(to: .main) { data, error in
                MainActor.assumeIsolated {
                    if let data {
                        AltitudeService.shared.pressure = data.pressure.doubleValue
                        AltitudeService.shared.pressureAt = Date()
                    } else if let error {
                        Log.write("⚠️ 氣壓計錯誤：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    /// 氣壓換算高度差（公尺）；比基準低是負的
    nonisolated static func heightChange(from base: Double, to current: Double) -> Double {
        44_330 * (1 - pow(current / base, 0.190_263))
    }
}

// MARK: - 在不在家

enum HomeStatus: String {
    case home        // 確定在家：可以全力響
    case downstairs  // 位置在範圍內，但氣壓計說下樓了
    case away        // 確定在範圍外
    case unknown     // 不確定：一律不響

    var title: String {
        switch self {
        case .home: return "在家"
        case .downstairs: return "樓下"
        case .away: return "不在家"
        case .unknown: return "不確定"
        }
    }
}

struct HomeReading {
    let status: HomeStatus
    let detail: String
    var text: String { "\(status.title)（\(detail)）" }
}

enum HomeCheck {
    /// 定位精度要好過這個值才算「確定在家」
    static let accuracyLimit: CLLocationAccuracy = 100
    /// 定位超過這麼久沒更新就當作不確定
    static let maxAge: TimeInterval = 60

    /// - needsFloor: 早晨階段用。開了樓層判斷卻沒有氣壓讀數時，GPS 分不出大廳和家裡，所以算不確定
    static func evaluate(_ state: PoCState, location: CLLocation?, pressure: Double?, baseline: Double?,
                         needsFloor: Bool = false) -> HomeReading {
        guard let lat = state.homeLatitude, let lon = state.homeLongitude else {
            return HomeReading(status: .unknown, detail: "沒設定家的位置")
        }
        var drop: Double?
        var floorText = ""
        if state.floorCheckEnabled {
            if let pressure, let baseline {
                let change = AltitudeService.heightChange(from: baseline, to: pressure)
                drop = -change
                floorText = String(format: "，樓層 %+.1fm", change)
            } else if needsFloor {
                floorText = "，沒有樓層讀數"
            }
        }
        // 電梯和大廳常常收不到 GPS：氣壓計說下樓了就算下樓，不用等定位
        let isDown = drop.map { $0 >= Double(state.floorDropMeters) } ?? false

        guard let location, location.horizontalAccuracy >= 0 else {
            return HomeReading(status: isDown ? .downstairs : .unknown, detail: "還沒有定位" + floorText)
        }
        let age = Date().timeIntervalSince(location.timestamp)
        let distance = location.distance(from: CLLocation(latitude: lat, longitude: lon))
        let accuracy = location.horizontalAccuracy
        let radius = Double(state.homeRadius)
        var detail = "距離 \(Int(distance))m ±\(Int(accuracy))m"
        if age > 5 { detail += "，\(Int(age)) 秒前" }
        detail += floorText

        if age <= maxAge && distance - accuracy > radius && accuracy <= 300 {
            return HomeReading(status: .away, detail: detail)
        }
        if isDown { return HomeReading(status: .downstairs, detail: detail) }
        guard age <= maxAge else { return HomeReading(status: .unknown, detail: detail) }
        if needsFloor && state.floorCheckEnabled && drop == nil {
            return HomeReading(status: .unknown, detail: detail)
        }
        if accuracy <= accuracyLimit && distance <= radius {
            return HomeReading(status: .home, detail: detail)
        }
        return HomeReading(status: .unknown, detail: detail)
    }
}

// MARK: - 早晨階段

/// 掃碼後到離家：每 N 分鐘清醒確認、出門時間檢查、遲到按鈕、離家自動結束。
/// 硬性規則：全力響鈴前一定先確認在家；不在家或不確定就不響。
@MainActor
final class MorningController {
    static let shared = MorningController()

    private var decideSince: Date?
    private var awaySince: Date?
    private var emptySince: Date?
    private var noFloorSince: Date?
    private var lastStatus: HomeStatus?
    private var servicesOn = false
    private var rebaselineUntil: Date?
    private var syncedSignature = ""
    private let heartbeatKey = "morningHeartbeat"

    static let notificationIDs = ["morning-check", "morning-remind", "morning-depart"]

    func reading(_ state: PoCState) -> HomeReading {
        HomeCheck.evaluate(state,
                           location: LocationService.shared.lastLocation,
                           pressure: AltitudeService.shared.freshPressure,
                           baseline: state.morning?.baselinePressure,
                           needsFloor: state.morning != nil)
    }

    func isHomeNow() -> Bool {
        let state = Store.load()
        let r = reading(state)
        if r.status != .home { Log.write("📍 要響之前確認位置：\(r.text)") }
        return r.status == .home
    }

    // MARK: 開始 / 結束

    /// 鬧鐘掃碼成功後呼叫
    func startAfterWake() {
        let s = Store.load()
        let now = Date()
        if let reason = s.morningSkipReason(now: now) {
            Log.write("🌅 不進入早晨階段：\(reason)")
            return
        }
        guard let alarm = s.alarmDate else { return }
        let interval = max(60, s.checkIntervalMinutes * 60)
        var depart = s.departAt ?? s.departure(after: alarm)
        if depart.timeIntervalSince(alarm) > PoCState.maxDepartGap { depart = s.departure(after: alarm) }  // 舊版上膛時存的
        if depart < now.addingTimeInterval(TimeInterval(interval)) {
            depart = now.addingTimeInterval(TimeInterval(interval))
        }
        begin(MorningSession(startedAt: now, baseDepartAt: depart,
                             nextCheckAt: now.addingTimeInterval(TimeInterval(interval)),
                             intervalSeconds: interval, responseSeconds: s.responseSeconds,
                             lateCapMinutes: s.lateCapMinutes, isTest: false))
    }

    /// 測試：1 分鐘確認一次、4 分鐘後出門、出門後 10 分鐘結束
    func startTest() {
        let s = Store.load()
        guard s.morning == nil, !s.phase.missionPending, s.hasHome else { return }
        let now = Date()
        begin(MorningSession(startedAt: now, baseDepartAt: now.addingTimeInterval(240),
                             nextCheckAt: now.addingTimeInterval(60),
                             intervalSeconds: 60, responseSeconds: min(s.responseSeconds, 40),
                             lateCapMinutes: 10, isTest: true))
    }

    private func begin(_ session: MorningSession) {
        Store.update { $0.morning = session }
        UserDefaults.standard.set(Date(), forKey: heartbeatKey)
        decideSince = nil
        awaySince = nil
        emptySince = nil
        lastStatus = nil
        rebaselineUntil = Date().addingTimeInterval(60)
        startServices()
        let f = Self.clock
        Log.write("🌅 早晨階段開始\(session.isTest ? "（測試）" : "")：出門時間 \(f.string(from: session.departAt))，每 \(session.intervalSeconds / 60) 分鐘確認、回應 \(session.responseSeconds) 秒、遲到上限 \(session.lateCapMinutes) 分")
        syncNotifications(force: true)
    }

    /// 早就該結束卻還留著的（App 被殺掉過）：上膛前先清掉，免得被「早晨階段進行中」擋住
    func endIfExpired() {
        guard let m = Store.load().morning, Date() >= m.endsAt else { return }
        end(reason: "已超過最晚結束時間", departed: false)
    }

    private func end(reason: String, departed: Bool) {
        let before = Store.load()
        guard let m = before.morning else { return }
        let wasRinging = m.ringing && before.phase.missionPending
        Store.update {
            if wasRinging { $0.phase = .verified }
            $0.morning = nil
        }
        if wasRinging {
            AlarmController.disarm(reason: "早晨階段結束")
            KeepAlive.shared.setSiren(false)
        }
        removeNotifications()
        stopServices()
        UserDefaults.standard.removeObject(forKey: heartbeatKey)
        if !m.isTest {
            SleepStore.recordMorning(departedAt: departed ? Date() : nil, failed: m.failed)
        }
        Log.write("🏁 早晨階段結束（\(reason)）：確認通過 \(m.passed) 次、沒回應 \(m.failed) 次、不在家沒響 \(m.skippedNotHome) 次、遲到 \(m.lateMinutes) 分")
    }

    private func startServices() {
        guard !servicesOn else { return }
        servicesOn = true
        LocationService.shared.want("morning", true)
        AltitudeService.shared.want("morning", true)
    }

    private func stopServices() {
        guard servicesOn else { return }
        servicesOn = false
        LocationService.shared.want("morning", false)
        AltitudeService.shared.want("morning", false)
    }

    // MARK: 使用者操作

    /// 清醒確認：輸入正確的 2 位數
    @discardableResult
    func answer(_ text: String) -> Bool {
        let s = Store.load()
        let now = Date()
        guard let m = s.morning, !m.ringing, now >= m.nextCheckAt else { return false }
        guard text == m.code else {
            Log.write("❌ 清醒確認輸入錯誤（\(text)）")
            return false
        }
        let took = Int(now.timeIntervalSince(m.nextCheckAt))
        let pressure = AltitudeService.shared.freshPressure
        Store.update {
            guard var mm = $0.morning else { return }
            mm.passed += 1
            mm.nextCheckAt = now.addingTimeInterval(TimeInterval(mm.intervalSeconds))
            mm.code = MorningSession.newCode()
            // 還在同一層（差不到 3 公尺）就順便更新氣壓基準，抵消天氣造成的飄移
            if let pressure, let base = mm.baselinePressure,
               abs(AltitudeService.heightChange(from: base, to: pressure)) < 3 {
                mm.baselinePressure = pressure
            }
            $0.morning = mm
        }
        decideSince = nil
        Log.write("✅ 清醒確認通過（\(took) 秒）")
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Self.notificationIDs)
        syncNotifications(force: true)
        return true
    }

    /// 遲到按鈕：出門時間 +10 分鐘，有上限
    func addLate() {
        let s = Store.load()
        guard let m = s.morning, !m.departHandled, m.lateMinutes < m.lateCapMinutes else { return }
        let updated = Store.update {
            $0.morning?.lateMinutes = min(m.lateCapMinutes, m.lateMinutes + 10)
        }
        if let mm = updated.morning {
            Log.write("⏳ 晚點出門：延後 \(mm.lateMinutes) 分，出門時間 \(Self.clock.string(from: mm.departAt))")
        }
        syncNotifications(force: true)
    }

    /// 早晨響鈴掃碼成功（AppModel.verifySuccess 已把 phase 改回 verified）
    func ringScanned() {
        rebaselineUntil = Date().addingTimeInterval(60)
        emptySince = nil
        decideSince = nil
        if let p = AltitudeService.shared.freshPressure {
            Store.update { $0.morning?.baselinePressure = p }
            rebaselineUntil = nil
        }
        syncNotifications(force: true)
    }

    // MARK: 每 2 秒

    func tick() async {
        let s = Store.load()
        guard let m = s.morning else {
            if servicesOn { stopServices() }
            return
        }
        startServices()
        let now = Date()
        heartbeat(now)

        // 時間上限：放最前面，不管定位狀態都要能結束
        if now >= m.endsAt {
            end(reason: "出門時間後超過上限仍未離家", departed: false)
            return
        }

        // 氣壓基準：掃碼後 1 分鐘內拿第一個讀數（掃碼的地方一定在家）
        // （App 剛好在這 1 分鐘內重開過也要繼續拿）
        if rebaselineUntil == nil, m.baselinePressure == nil, now < m.startedAt.addingTimeInterval(60) {
            rebaselineUntil = m.startedAt.addingTimeInterval(60)
        }
        if let until = rebaselineUntil {
            if let p = AltitudeService.shared.freshPressure {
                Store.update { $0.morning?.baselinePressure = p }
                rebaselineUntil = nil
            } else if now > until {
                rebaselineUntil = nil
                Log.write("⚠️ 掃碼後 1 分鐘內拿不到氣壓讀數，分不出樓下，這次早晨階段不會響")
            }
        }

        let r = reading(Store.load())
        if r.status != lastStatus {
            lastStatus = r.status
            Log.write("📍 位置：\(r.text)")
        }

        // 1. 離家：連續 30 秒確定在範圍外 → 今天結束
        if r.status == .away {
            awaySince = awaySince ?? now
            if m.ringing && s.phase.missionPending {
                stopRing(reason: "離家：\(r.detail)")
            }
            if let since = awaySince, now.timeIntervalSince(since) >= 30 {
                end(reason: "離家，\(r.detail)", departed: true)
                return
            }
            return
        }
        awaySince = nil

        // 2. 早晨響鈴中
        if m.ringing {
            await ringingTick(s, r, now)
            return
        }
        emptySince = nil
        noFloorSince = nil
        guard !s.phase.missionPending else { return }  // 測試時 phase 可能是 idle
        syncNotifications(force: false)

        // 3. 出門時間到
        if !m.departHandled && now >= m.departAt {
            await decide(kind: "出門時間到了", isDeparture: true, r, now)
            return
        }

        // 4. 清醒確認逾時
        if now >= m.deadline {
            if decideSince == nil && now.timeIntervalSince(m.deadline) > 120 {
                // App 曾被暫停，逾時很久才發現：不補響
                Store.update {
                    $0.morning?.failed += 1
                    $0.finishMorningRing(now: now)
                }
                Log.write("⚠️ 清醒確認逾時 \(Int(now.timeIntervalSince(m.deadline))) 秒才發現（App 曾被暫停），不補響")
                return
            }
            await decide(kind: "清醒確認沒回應", isDeparture: false, r, now)
        }
    }

    /// 該響了：在家才響，樓下／不在家不響，不確定就再等最多 60 秒
    private func decide(kind: String, isDeparture: Bool, _ r: HomeReading, _ now: Date) async {
        if decideSince == nil {
            decideSince = now
            Log.write("⏱️ \(kind) → 確認位置")
        }
        switch r.status {
        case .home:
            decideSince = nil
            await startRing(kind: kind, isDeparture: isDeparture, detail: r.detail)
        case .unknown where now.timeIntervalSince(decideSince ?? now) < 60:
            return
        default:
            decideSince = nil
            Store.update {
                guard var m = $0.morning else { return }
                m.skippedNotHome += 1
                if isDeparture { m.departHandled = true } else { m.failed += 1 }
                $0.morning = m
                if !isDeparture { $0.finishMorningRing(now: now) }
            }
            Log.write("🔕 \(kind)，但\(r.status.title)（\(r.detail)）→ 不響")
        }
    }

    private func startRing(kind: String, isDeparture: Bool, detail: String) async {
        Store.update {
            $0.phase = .armed
            $0.pendingScan = false
            $0.alarmDate = Date().addingTimeInterval(2)
            guard var m = $0.morning else { return }
            m.ringing = true
            m.ringKind = kind
            if isDeparture { m.departHandled = true } else { m.failed += 1 }
            $0.morning = m
        }
        removeNotifications()
        Log.write("🚨 \(kind)，在家（\(detail)）→ 全力響，要掃碼才停")
        await AlarmController.scheduleSequence(startIn: 2, reason: "早晨：\(kind)")
    }

    /// 響鈴中確定不在家／下樓 → 停掉全部
    private func stopRing(reason: String) {
        Store.update {
            $0.phase = .verified
            $0.pendingScan = false
            $0.finishMorningRing()
        }
        AlarmController.disarm(reason: "早晨響鈴自動停（\(reason)）")
        KeepAlive.shared.setSiren(false)
        emptySince = nil
        Log.write("🔕 早晨響鈴自動停：\(reason)")
    }

    private func ringingTick(_ s: PoCState, _ r: HomeReading, _ now: Date) async {
        guard s.phase.missionPending else {
            // phase 已被改回（例如按停止時判斷不在家）
            Store.update { $0.finishMorningRing(now: now) }
            return
        }
        if r.status == .downstairs {
            stopRing(reason: "下樓了：\(r.detail)")
            return
        }
        // 響到一半氣壓計沒讀數：人下樓也看不出來。等 60 秒還沒恢復就停
        if s.floorCheckEnabled && (AltitudeService.shared.freshPressure == nil || s.morning?.baselinePressure == nil) {
            noFloorSince = noFloorSince ?? now
            if let since = noFloorSince, now.timeIntervalSince(since) >= 60 {
                stopRing(reason: "分不出樓層：\(r.detail)")
                return
            }
        } else {
            noFloorSince = nil
        }
        // 按停止後（Intent 交給 App 判斷時）沒有鬧鐘：在家才重排。讀不到清單時不能當成沒有
        guard let list = try? AlarmManager.shared.alarms, list.isEmpty else {
            emptySince = nil
            return
        }
        emptySince = emptySince ?? now
        guard let since = emptySince, now.timeIntervalSince(since) >= Double(max(3, s.rearmSeconds) + 3) else { return }
        switch r.status {
        case .home:
            emptySince = nil
            Log.write("🔁 早晨響鈴被停掉，在家 → 重響")
            await AlarmController.scheduleSequence(startIn: 1, reason: "早晨：恢復響鈴")
        case .unknown where now.timeIntervalSince(since) < 60:
            return
        default:
            stopRing(reason: "被停掉後\(r.status.title)（\(r.detail)）")
        }
    }

    private func heartbeat(_ now: Date) {
        let d = UserDefaults.standard
        if let last = d.object(forKey: heartbeatKey) as? Date, now.timeIntervalSince(last) > 30 {
            Log.write("⚠️ 早晨階段中 App 停了約 \(Int(now.timeIntervalSince(last))) 秒（被系統暫停或殺掉，這段期間不會響）")
        }
        d.set(now, forKey: heartbeatKey)
    }

    // MARK: 通知（只是提醒，全力響鈴另外判斷）

    private func removeNotifications() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: Self.notificationIDs)
        syncedSignature = ""
    }

    /// 依目前的早晨狀態重排通知；內容沒變就不動（tick 每 2 秒會叫）
    func syncNotifications(force: Bool) {
        let s = Store.load()
        guard let m = s.morning, !m.ringing, !s.phase.missionPending else {
            if !syncedSignature.isEmpty { removeNotifications() }
            return
        }
        let signature = "\(m.nextCheckAt.timeIntervalSince1970)-\(m.departAt.timeIntervalSince1970)-\(m.departHandled)"
        guard force || signature != syncedSignature else { return }
        syncedSignature = signature

        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: Self.notificationIDs)
        let now = Date()
        let half = m.responseSeconds / 2

        func add(_ id: String, at date: Date, title: String, body: String) {
            let wait = date.timeIntervalSince(now)
            guard wait > 0.5 else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: wait, repeats: false)
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }

        add("morning-check", at: m.nextCheckAt, title: "清醒確認",
            body: "\(m.responseSeconds) 秒內打開起床，輸入畫面上的 2 位數。沒回應而且在家會全力響。")
        add("morning-remind", at: m.nextCheckAt.addingTimeInterval(TimeInterval(half)), title: "還沒確認！",
            body: "再 \(m.responseSeconds - half) 秒沒輸入，在家就會全力響。")
        if !m.departHandled {
            add("morning-depart", at: m.departAt.addingTimeInterval(-300), title: "5 分鐘後出門",
                body: "\(Self.clock.string(from: m.departAt)) 還在家會全力響。要晚一點出門，在 App 按「晚點出門」。")
        }
    }

    static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
}
