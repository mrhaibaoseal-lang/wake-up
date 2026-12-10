import Foundation
import Security
import SwiftUI
import UIKit

/// 起床訊號：掃碼／NFC 解除鬧鐘成功後，把「幾點解鎖」送到使用者自己的 LazyTodo Worker，
/// 讓 Muse 看到後推今日摘要。
///
/// 安全底線：
/// - 只送出、不接收任何指令。Worker 回什麼都不會影響鬧鐘（沒有遠端解鎖、改時間、取消）。
/// - 在驗證成功、鬧鐘已解除之後才排送，fire-and-forget，絕不擋住或延遲解鎖。
/// - 送不出去就留著（最多 5 筆、36 小時內），下次打開 App 再補送。
/// - 網址存 UserDefaults，token 存 Keychain；這個 repo 是公開的，兩者都不進版控。
@MainActor
enum UnlockSignal {
    private static let defaults = UserDefaults.standard
    private static let enabledKey = "unlockSignal.enabled"
    private static let urlKey = "unlockSignal.baseURL"
    private static let pendingKey = "unlockSignal.pending"
    private static let lastResultKey = "unlockSignal.lastResult"
    private static let keychainAccount = "unlockSignal.token"
    private static var sending = false

    static var enabled: Bool {
        get { defaults.bool(forKey: enabledKey) }
        set { defaults.set(newValue, forKey: enabledKey) }
    }

    static var baseURL: String {
        get { defaults.string(forKey: urlKey) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: urlKey) }
    }

    static var hasToken: Bool { Keychain.read(keychainAccount) != nil }

    static func setToken(_ token: String) {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { Keychain.delete(keychainAccount) } else { Keychain.save(t, account: keychainAccount) }
    }

    /// 最近一次送出的結果（設定頁顯示）
    static var lastResult: String {
        get { defaults.string(forKey: lastResultKey) ?? "還沒送過" }
        set { defaults.set(newValue, forKey: lastResultKey) }
    }

    static var isConfigured: Bool { enabled && endpoint("/wake/ping") != nil && hasToken }

    /// 解鎖成功時呼叫。只記下時間並在背景送出，立刻返回。
    static func record(_ date: Date) {
        guard isConfigured else { return }
        var list = pending
        list.append(Int64((date.timeIntervalSince1970 * 1000).rounded()))
        pending = list
        Log.write("📤 起床訊號：記下解鎖時間，背景送出")
        Task { await flush() }
    }

    /// 補送還沒送成功的（回前景時呼叫）
    static func flush() async {
        guard isConfigured, !sending, !pending.isEmpty,
              let url = endpoint("/wake/unlock"), let token = Keychain.read(keychainAccount) else { return }
        sending = true
        defer { sending = false }
        // 給一點背景時間：解鎖後馬上切走 App 也送得完
        let bg = UIApplication.shared.beginBackgroundTask(withName: "unlockSignal")
        defer { if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) } }

        for ms in pending {
            var request = URLRequest(url: url, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["unlockedAt": ms])
            let status = await send(request)
            let stamp = Date().formatted(date: .omitted, time: .shortened)
            switch status {
            case 200:
                remove(ms)
                lastResult = "✅ \(stamp) 已送出"
                Log.write("📤 起床訊號已送出")
            case 401, 422:
                // token 錯或時間不被接受：重送也沒用，丟掉
                remove(ms)
                lastResult = status == 401 ? "❌ \(stamp) token 不對" : "❌ \(stamp) 時間不被接受"
                Log.write("📤 起床訊號被拒（HTTP \(status)），不再重送")
            default:
                lastResult = "⚠️ \(stamp) 送不出去（\(status == 0 ? "沒網路或逾時" : "HTTP \(status)")），下次打開 App 再送"
                Log.write("📤 起床訊號送不出去（\(status)），留著下次補送")
                return
            }
        }
    }

    /// 設定頁的「測試連線」：只檢查網址和 token，不會記成今天起床。
    static func test() async -> String {
        guard let url = endpoint("/wake/ping") else { return "❌ 網址要是 https:// 開頭" }
        guard let token = Keychain.read(keychainAccount) else { return "❌ 還沒貼 token" }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        switch await send(request) {
        case 200: return "✅ 連線成功"
        case 401: return "❌ token 不對"
        case 404: return "❌ 網址不對（Worker 還沒更新？）"
        case 0: return "❌ 連不上（沒網路或網址錯）"
        case let s: return "❌ HTTP \(s)"
        }
    }

    // MARK: 內部

    private static var pending: [Int64] {
        get {
            let cutoff = Int64((Date().timeIntervalSince1970 - 36 * 3600) * 1000)
            return ((defaults.array(forKey: pendingKey) as? [NSNumber]) ?? []).map(\.int64Value).filter { $0 >= cutoff }
        }
        set { defaults.set(Array(newValue.suffix(5)).map { NSNumber(value: $0) }, forKey: pendingKey) }
    }

    private static func remove(_ ms: Int64) {
        pending = pending.filter { $0 != ms }
    }

    private static func endpoint(_ path: String) -> URL? {
        var base = baseURL
        while base.hasSuffix("/") { base.removeLast() }
        guard base.lowercased().hasPrefix("https://"), let url = URL(string: base + path), url.host != nil else { return nil }
        return url
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// 回傳 HTTP 狀態碼；連不上回 0
    private static func send(_ request: URLRequest) async -> Int {
        do {
            let (_, response) = try await session.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            return 0
        }
    }
}

// MARK: - Keychain（只有這個 App 讀得到；換手機或刪 App 後要重貼）

private enum Keychain {
    private static let service = "app.calcite3909.scorpio3556.unlockSignal"

    static func save(_ value: String, account: String) {
        delete(account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func read(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - 設定頁區塊（進階 → 起床訊號）

struct UnlockSignalSection: View {
    let locked: Bool
    @State private var enabled = UnlockSignal.enabled
    @State private var url = UnlockSignal.baseURL
    @State private var tokenInput = ""
    @State private var hasToken = UnlockSignal.hasToken
    @State private var status = UnlockSignal.lastResult
    @State private var testing = false

    var body: some View {
        Section {
            Toggle("解鎖後送出起床時間", isOn: $enabled)
                .onChange(of: enabled) { _, on in UnlockSignal.enabled = on }
            TextField("Worker 網址（https://…）", text: $url)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .onSubmit { UnlockSignal.baseURL = url }
            SecureField(hasToken ? "起床 token（已儲存，貼新的會取代）" : "起床 token（ltw_ 開頭）", text: $tokenInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("儲存") {
                UnlockSignal.baseURL = url
                if !tokenInput.isEmpty {
                    UnlockSignal.setToken(tokenInput)
                    tokenInput = ""
                    hasToken = UnlockSignal.hasToken
                }
                status = "已儲存"
            }
            Button(testing ? "測試中…" : "測試連線") {
                UnlockSignal.baseURL = url
                testing = true
                Task {
                    status = await UnlockSignal.test()
                    testing = false
                }
            }
            .disabled(testing)
            if hasToken {
                Button("刪除 token", role: .destructive) {
                    UnlockSignal.setToken("")
                    hasToken = false
                    status = "token 已刪除"
                }
            }
            Text(status).font(.caption).foregroundStyle(.secondary)
        } header: {
            Text("起床訊號（給 Muse）")
        } footer: {
            Text("掃碼解除鬧鐘後，只把「幾點解鎖」送到你的 LazyTodo Worker，Muse 看到就推今日摘要。只送不收，不會影響鬧鐘；送不出去會在下次打開 App 補送。網址和 token 在 Worker 的 /wake/setup 頁取得，測試連線不會記成今天起床。")
        }
        .disabled(locked)
    }
}
