import UIKit
import UserNotifications
import AlarmKit

/// App 被滑掉（上膛中）時的備援：排一顆新的鬧鐘，再排一串時效性通知。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func applicationWillTerminate(_ application: UIApplication) {
        TerminationGuard.handle()
    }
}

enum TerminationGuard {
    static func handle() {
        let state = Store.load()
        if state.morning != nil && !state.phase.missionPending {
            Log.write("💀 早晨階段中 App 被滑掉：之後的清醒確認只剩通知，不會全力響")
        }
        guard state.phase.missionPending else { return }
        // 還沒到響鈴時間：原本排好的系統鬧鐘要留著，不能取消它、改成現在就響
        if state.morning == nil, let alarm = state.alarmDate, alarm > Date() {
            Log.write("💀 App 在響鈴前被關掉：系統鬧鐘保留在原本時間")
            NotificationBurst.warnClosed(alarm: alarm)
            if let list = try? AlarmManager.shared.alarms, list.isEmpty {
                reschedule(startIn: alarm.timeIntervalSinceNow)
            }
            return
        }
        if state.morning?.ringing == true {
            let home = MainActor.assumeIsolated { MorningController.shared.isHomeNow() }
            guard home else {
                Log.write("💀 早晨響鈴中 App 被滑掉，不確定在家 → 不排備援")
                return
            }
        }
        Log.write("💀 App 在上膛中被滑掉 → 啟動備援")

        // 1. 通知連發（最快，先排）。早晨階段不排：會連響 5 分鐘，那時人可能已經下樓
        if state.morning == nil { NotificationBurst.schedule() }

        // 2. 2 秒後換一顆新的（新的才有聲音），排好才取消正在響（可能已被靜音）的
        reschedule(startIn: 2)
    }

    private static func reschedule(startIn seconds: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await AlarmController.scheduleSequence(startIn: seconds, reason: "App 被滑掉", keepOldUntilReady: true)
            done.signal()
        }
        if done.wait(timeout: .now() + 3) == .timedOut {
            Log.write("⚠️ 被滑掉時排鬧鐘逾時")
        }
    }
}

enum NotificationBurst {
    static let count = 60          // 系統上限 64 則待發通知
    static let interval: TimeInterval = 5

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            Log.write("通知授權：\(granted ? "允許" : "拒絕")\(error.map { "（\($0)）" } ?? "")")
        }
    }

    static func schedule() {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        let group = DispatchGroup()
        let latest = Store.load()
        for i in 0..<count {
            let content = UNMutableNotificationContent()
            content.title = "起床！鬧鐘 App 被關掉了"
            content.body = "去\(latest.scanLocation)\(latest.unlockMethod.actionText)才會停"
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 3 + Double(i) * interval, repeats: false)
            group.enter()
            center.add(UNNotificationRequest(identifier: "burst-\(i)", content: content, trigger: trigger)) { _ in
                group.leave()
            }
        }
        if group.wait(timeout: .now() + 1.5) == .timedOut {
            Log.write("⚠️ 通知連發排程逾時（可能只排了一部分）")
        } else {
            Log.write("📣 排好 \(count) 則通知（每 \(Int(interval))s 一則）")
        }
    }

    /// 響鈴前 App 就被關掉：系統鬧鐘還在，但 App 警報聲與刷新都沒了，提醒打開 App
    static func warnClosed(alarm: Date) {
        let content = UNMutableNotificationContent()
        content.title = "起床 App 被關掉了"
        content.body = "\(alarm.formatted(date: .omitted, time: .shortened)) 的鬧鐘還會響，但按鍵就能弄安靜。打開 App 恢復完整保護。"
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        let done = DispatchSemaphore(value: 0)
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "app-closed", content: content, trigger: trigger)
        ) { _ in done.signal() }
        _ = done.wait(timeout: .now() + 1)
    }

    static func clear() {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }
}
