import SwiftUI
import UIKit

/// 主畫面上的早晨階段卡片：清醒確認輸入、出門時間、晚點出門。
struct MorningCard: View {
    @Environment(AppModel.self) private var model
    @State private var input = ""
    @State private var wrong = false
    @FocusState private var focused: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let m = model.state.morning {
                content(m, now: context.date)
            }
        }
    }

    private func time(_ date: Date) -> String { MorningController.clock.string(from: date) }

    private func content(_ m: MorningSession, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(m.isTest ? "早晨階段（測試）" : "早晨階段", systemImage: "sunrise.fill")
                    .font(.headline)
                    .foregroundStyle(Color.wakeAccent)
                Spacer()
            }
            Text("📍 \(model.homeReadingText)")
                .font(.caption)
                .foregroundStyle(.secondary)

            if now >= m.nextCheckAt && !m.ringing {
                prompt(m, now: now)
            } else {
                HStack {
                    Text("下次清醒確認")
                    Spacer()
                    Text(time(m.nextCheckAt)).bold()
                }
            }

            Divider()

            HStack {
                Text("出門時間")
                Spacer()
                Text(time(m.departAt)).bold()
                if m.lateMinutes > 0 {
                    Text("（延後 \(m.lateMinutes) 分）").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !m.departHandled {
                let left = m.lateCapMinutes - m.lateMinutes
                Button {
                    model.lateDeparture()
                } label: {
                    Label("晚點出門 +10 分", systemImage: "clock.badge.exclamationmark")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .disabled(left <= 0)
                Text(left > 0 ? "今天還能延後 \(left) 分鐘。出門時間到還在家會全力響。" : "今天不能再延後了。出門時間到還在家會全力響。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("出門時間過了，離開家就會自動結束。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("離家約 \(model.state.homeRadius) 公尺會自動結束；最晚 \(time(m.endsAt)) 結束。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .card()
    }

    private func prompt(_ m: MorningSession, now: Date) -> some View {
        let remaining = Int(m.deadline.timeIntervalSince(now))
        return VStack(spacing: 10) {
            Text("清醒確認").font(.title2.bold())
            Text("輸入這兩個數字").font(.subheadline).foregroundStyle(.secondary)
            Text(m.code)
                .font(.system(size: 64, weight: .heavy, design: .monospaced))
                .kerning(8)
            TextField("", text: $input)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .font(.system(size: 34, weight: .bold, design: .monospaced))
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                .focused($focused)
                .onAppear { focused = true }
                .onChange(of: input) { _, value in
                    let digits = value.filter(\.isNumber)
                    if digits != value { input = digits; return }
                    guard digits.count >= 2 else { return }
                    wrong = !model.answerMorning(String(digits.prefix(2)))
                    input = ""
                }
            if wrong {
                Text("數字不對，再看一次").font(.callout.weight(.semibold)).foregroundStyle(.red)
            }
            Text(remaining > 0 ? "剩 \(remaining) 秒，沒輸入而且在家會全力響" : "時間到，正在確認你在不在家…")
                .font(.footnote)
                .foregroundStyle(remaining > 0 ? .orange : .red)
        }
        .frame(maxWidth: .infinity)
    }
}

/// 「起床到出門」設定。上膛中與早晨階段中鎖住。
struct MorningSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var uiBaseline: Double?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            list
        }
        .navigationTitle("起床到出門")
        .toolbar(.visible, for: .navigationBar)
        .onAppear {
            LocationService.shared.want("ui", true)
            AltitudeService.shared.want("ui", true)
        }
        .onDisappear {
            LocationService.shared.want("ui", false)
            AltitudeService.shared.want("ui", false)
        }
    }

    private var list: some View {
        let location = LocationService.shared
        let altitude = AltitudeService.shared
        return List {
            Section {
                Toggle("掃碼後進入早晨階段", isOn: model.binding(\.morningEnabled))
                    .disabled(model.locked)
            } footer: {
                Text("掃 QR／NFC 起床後，每隔一段時間跳通知請你輸入 2 位數；沒回應而且確定在家才全力響。出門時間到還在家也會全力響。離開家就自動結束。不在家或定位不確定時一律不響。")
            }

            Section {
                Button {
                    model.setHomeFromCurrentLocation()
                } label: {
                    Label(model.homeSetupBusy ? "定位中…" : (model.state.hasHome ? "用目前位置重新設定家" : "用目前位置設為家"),
                          systemImage: "house.fill")
                }
                .disabled(model.locked || model.homeSetupBusy)
                if let message = model.homeSetupMessage {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
                LabeledContent("家的位置", value: model.state.hasHome
                               ? "已設定（±\(Int(model.state.homeAccuracy ?? 0))m）" : "未設定")
                Stepper("離家 \(model.state.homeRadius) 公尺算出門",
                        value: model.binding(\.homeRadius), in: 60...300, step: 10)
                    .disabled(model.locked)
                LabeledContent("現在", value: model.homeReadingText)
                LabeledContent("定位權限", value: location.statusText)
                if !location.isAlways || location.reducedAccuracy {
                    Button("打開系統設定（定位選「永遠」、開「精確位置」）") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
            } header: {
                Text("家")
            } footer: {
                Text("在家裡（最好在 QR Code 旁邊）按一次。定位精度要在 \(Int(HomeCheck.accuracyLimit)) 公尺內、距離在範圍內才算在家。位置只存在手機。")
            }

            Section {
                Stepper("沒選出門時間：鬧鐘後 \(model.state.departOffsetMinutes) 分",
                        value: model.binding(\.departOffsetMinutes), in: 10...180, step: 5)
                Stepper("每 \(model.state.checkIntervalMinutes) 分鐘確認一次",
                        value: model.binding(\.checkIntervalMinutes), in: 3...30)
                Stepper("\(model.state.responseSeconds) 秒內要回應",
                        value: model.binding(\.responseSeconds), in: 30...300, step: 10)
                Stepper("晚點出門最多 \(model.state.lateCapMinutes) 分",
                        value: model.binding(\.lateCapMinutes), in: 0...60, step: 10)
            } header: {
                Text("時間")
            } footer: {
                Text("出門時間在首頁上膛的地方選，會沿用到下次。還沒選過時才用「鬧鐘後 N 分」。晚點出門每按一次 +10 分鐘。出門時間後 1 小時還沒離家也會自動結束。")
            }
            .disabled(model.locked)

            Section {
                Toggle("用氣壓計偵測下樓", isOn: model.binding(\.floorCheckEnabled))
                Stepper("比掃碼時低 \(model.state.floorDropMeters) 公尺算樓下",
                        value: model.binding(\.floorDropMeters), in: 4...20)
                LabeledContent("氣壓計", value: !altitude.available ? "這支手機不能用"
                               : (altitude.authorized ? "可用" : "沒有「動作與健身」權限"))
                LabeledContent("高度變化（相對打開本頁）", value: heightText)
            } header: {
                Text("樓層")
            } footer: {
                Text("GPS 分不出大廳和家裡。掃碼時記下高度，之後比那時低超過設定值（例如搭電梯下樓）就當作不在家：不響，正在響也會停。讀不到氣壓計時分不出樓下，一律不響（系統設定要允許「動作與健身」）。")
            }
            .disabled(model.locked)

            Section {
                Button("測試早晨流程") { model.startMorningTest() }
                    .disabled(model.locked || !model.state.hasHome)
            } footer: {
                Text("馬上開始：1 分鐘後第一次確認、4 分鐘後是出門時間、再 10 分鐘自動結束。測試中也會全力響（在家時）。")
            }
        }
    }

    private var heightText: String {
        guard let p = AltitudeService.shared.freshPressure else { return "—" }
        if uiBaseline == nil {
            DispatchQueue.main.async { uiBaseline = p }
            return "0.0 m"
        }
        guard let base = uiBaseline else { return "—" }
        return String(format: "%+.1f m", AltitudeService.heightChange(from: base, to: p))
    }
}
