import SwiftUI

// MARK: - 共用樣式

extension Color {
    static let wakeAccent = Color(red: 1.0, green: 0.45, blue: 0.22)
    static let wakeCard = Color(white: 0.11)
}

extension View {
    func card() -> some View {
        padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.wakeCard, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

struct RowLabel: View {
    let icon: String
    let title: String
    var detail: String? = nil
    var tint: Color = .wakeAccent
    var showChevron = true

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 28)
            Text(title).foregroundStyle(.primary)
            Spacer(minLength: 8)
            if let detail {
                Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            if showChevron {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

struct CheckRow: View {
    let title: String
    let detail: String
    let ok: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.title3)
                .foregroundStyle(ok ? .green : .orange)
                .frame(width: 28)
            Text(title)
            Spacer()
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }
}

struct StatusPill: View {
    let phase: Phase

    var body: some View {
        let (text, color): (String, Color) = {
            switch phase {
            case .idle: return ("未上膛", .gray)
            case .armed, .buffer: return ("已上膛", .wakeAccent)
            case .verified: return ("已解除", .green)
            }
        }()
        Text(text)
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(color)
            .background(color.opacity(0.18), in: Capsule())
    }
}

// MARK: - 主畫面

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var tab = AppTab.alarm

    enum AppTab: Hashable { case alarm, weather, sleep, settings }

    var body: some View {
        @Bindable var model = model
        ZStack {
            TabView(selection: $tab) {
                AlarmTab()
                    .toolbar(model.showArmedOverlay ? .hidden : .visible, for: .tabBar)
                    .tabItem { Label("鬧鐘", systemImage: "alarm.fill") }
                    .tag(AppTab.alarm)
                WeatherTab()
                    .toolbar(model.showArmedOverlay ? .hidden : .visible, for: .tabBar)
                    .tabItem { Label("天氣", systemImage: "cloud.sun.fill") }
                    .tag(AppTab.weather)
                SleepView()
                    .toolbar(model.showArmedOverlay ? .hidden : .visible, for: .tabBar)
                    .tabItem { Label("睡眠", systemImage: "bed.double.fill") }
                    .tag(AppTab.sleep)
                SettingsTab()
                    .toolbar(model.showArmedOverlay ? .hidden : .visible, for: .tabBar)
                    .tabItem { Label("設定", systemImage: "gearshape.fill") }
                    .tag(AppTab.settings)
            }
            .tint(.wakeAccent)
            // 掃描與 QR 顯示掛在最外層：響鈴時（任何分頁）都叫得出掃描器
            .sheet(isPresented: $model.showQRScanner, onDismiss: { model.scannerDismissed() }) {
                QRScannerSheet()
            }
            .sheet(isPresented: $model.showQRCode) {
                QRCodeSheet(token: model.state.qrToken ?? "")
            }

            // 上膛／響鈴畫面蓋在分頁列之上：分頁列不能變成逃生口
            if model.showArmedOverlay && !model.showQRScanner {
                ArmedView()
                    .ignoresSafeArea()
                    .zIndex(1)
            }
        }
        .preferredColorScheme(.dark)
        .alert("⚠️ 沒有上膛成功", isPresented: Binding(get: { model.armProblem != nil },
                                                   set: { if !$0 { model.armProblem = nil } })) {
            Button("知道了") { model.armProblem = nil }
        } message: {
            Text("現在沒有鬧鐘。\(model.armProblem ?? "")")
        }
        .onChange(of: model.locked, initial: true) { _, locked in
            if locked { tab = .alarm }
        }
        // 解除成功後回到鬧鐘頁看密碼與天氣
        .onChange(of: model.state.phase) { _, phase in
            if phase == .verified { tab = .alarm }
        }
        // 早晨階段的清醒確認到了：切回鬧鐘頁，2 位數輸入卡片在那裡
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { now in
            if let m = model.state.morning, !m.ringing, now >= m.nextCheckAt, tab != .alarm {
                tab = .alarm
            }
        }
    }
}

/// 頁首：大標題＋右邊狀態
struct PageHeader: View {
    @Environment(AppModel.self) private var model
    let title: String
    let subtitle: String?

    init(title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
    }

    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 34, weight: .bold))
                if let subtitle {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
            StatusPill(phase: model.state.phase)
        }
        .padding(.top, 8)
    }
}

// MARK: - 鬧鐘分頁

struct AlarmTab: View {
    @Environment(AppModel.self) private var model
    @State private var alarmTime = Calendar.current.date(bySettingHour: 7, minute: 0, second: 0, of: Date()) ?? Date()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                PageHeader(title: "起床",
                           subtitle: "走到\(model.state.scanLocation)\(model.state.unlockMethod.actionText)才會停")
                if model.state.morning != nil && !model.state.phase.missionPending {
                    MorningCard()
                }
                // 早上解除後：密碼、天氣放最上面
                if model.state.phase == .verified {
                    if let code = model.state.guidedPasscode { passcodeCard(code) }
                    if model.state.weatherLatitude != nil { WeatherCard() }
                }
                alarmCard
                checklistCard
            }
            .padding(16)
        }
        .background(Color.black.ignoresSafeArea())
        .refreshable {
            model.refresh()
            model.updateWeather(reason: "手動", minInterval: 10)
        }
    }

    private func passcodeCard(_ code: String) -> some View {
        VStack(spacing: 10) {
            Label("鬧鐘已解除", systemImage: "checkmark.seal.fill")
                .font(.headline)
                .foregroundStyle(.green)
            Text(code)
                .font(.system(size: 52, weight: .bold, design: .monospaced))
                .kerning(6)
            Text("連按三下側邊按鈕，輸入這組密碼，再按「結束」離開引導使用模式。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .card()
    }

    private var alarmCard: some View {
        VStack(spacing: 8) {
            DatePicker("", selection: $alarmTime, displayedComponents: .hourAndMinute)
                .datePickerStyle(.wheel)
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .frame(height: 160)
                .clipped()
            Text(nextRingText)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if model.state.morningEnabled {
                HStack(spacing: 12) {
                    Image(systemName: "figure.walk.departure")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.wakeAccent)
                    Text("出門時間")
                    Spacer()
                    DatePicker("", selection: departBinding, displayedComponents: .hourAndMinute)
                        .labelsHidden()
                        .disabled(model.locked)
                }
                .padding(.top, 4)
                Text(departText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button {
                model.arm(at: alarmTime)
            } label: {
                Label("上膛", systemImage: "alarm.fill")
                    .font(.title3.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 16))
            .disabled(model.state.qrToken == nil || model.state.morning != nil)
            .padding(.top, 4)
            if model.state.morning != nil {
                Text("早晨階段進行中，出門後才能上膛")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if model.state.qrToken == nil {
                Text("請先到「設定」產生或恢復 QR Code")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .card()
    }

    /// 出門時間：存成一天中的第幾分鐘，沒選過就顯示鬧鐘後 N 分
    private var departBinding: Binding<Date> {
        Binding(
            get: {
                let alarm = AppModel.nextOccurrence(of: alarmTime)
                return model.state.departure(after: alarm)
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                let minutes = (parts.hour ?? 7) * 60 + (parts.minute ?? 30)
                model.state = Store.update { $0.departMinutes = minutes }
            }
        )
    }

    private var departText: String {
        let alarm = AppModel.nextOccurrence(of: alarmTime)
        let gap = max(0, Int(model.state.departure(after: alarm).timeIntervalSince(alarm) / 60))
        let text = gap >= 60 ? "\(gap / 60) 小時\(gap % 60 > 0 ? " \(gap % 60) 分" : "")" : "\(gap) 分"
        if model.state.departMinutes != nil && model.state.chosenDeparture(after: alarm) == nil {
            return "上次選的出門時間不適合這個鬧鐘（要在鬧鐘後 6 小時內），先用鬧鐘後 \(text)。到時還在家會全力響。"
        }
        return "鬧鐘後 \(text)。到時還在家會全力響。"
    }

    private var nextRingText: String {
        let next = AppModel.nextOccurrence(of: alarmTime)
        let minutes = max(0, Int(next.timeIntervalSinceNow / 60))
        let day = Calendar.current.isDateInToday(next) ? "今天" : "明天"
        let time = next.formatted(date: .omitted, time: .shortened)
        return "\(day) \(time) 響 · \(minutes / 60) 小時 \(minutes % 60) 分鐘後"
    }

    private var checklistCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("睡前檢查").font(.headline).padding(.bottom, 4)
            CheckRow(title: "QR Code", detail: model.state.qrToken == nil ? "未設定" : "已設定",
                     ok: model.state.qrToken != nil)
            CheckRow(title: "引導模式密碼", detail: model.state.guidedPasscode == nil ? "未設定" : "已設定",
                     ok: model.state.guidedPasscode != nil)
            CheckRow(title: "鬧鐘權限", detail: model.authState == "authorized" ? "已允許" : model.authState,
                     ok: model.authState == "authorized")
            CheckRow(title: "憑證", detail: model.profileText, ok: !model.profileWarning)
            if model.state.morningEnabled {
                CheckRow(title: "家的位置", detail: model.state.hasHome ? "已設定" : "未設定",
                         ok: model.state.hasHome)
                CheckRow(title: "定位權限", detail: LocationService.shared.statusText,
                         ok: LocationService.shared.isAlways && !LocationService.shared.reducedAccuracy)
                if model.state.floorCheckEnabled {
                    CheckRow(title: "動作與健身權限", detail: AltitudeService.shared.authorized ? "已允許" : "未允許",
                             ok: AltitudeService.shared.authorized)
                }
            }
            Text("上膛後：連按三下側邊按鈕 → 開始引導使用模式 → 插電")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 6)
        }
        .card()
    }
}

// MARK: - 天氣分頁

struct WeatherTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                PageHeader(title: "天氣", subtitle: model.state.cwaTown.map { "\(model.state.cwaCounty ?? "")\($0)" })
                if model.state.weatherLatitude != nil {
                    WeatherCard()
                } else {
                    Text("先在下面設定天氣位置（在家按一次就好）。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .card()
                }
                settingsCard
            }
            .padding(16)
        }
        .background(Color.black.ignoresSafeArea())
        .refreshable { model.updateWeather(reason: "手動", minInterval: 10) }
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("天氣設定").font(.headline).padding(.bottom, 8)

            Button { model.setWeatherLocationFromGPS() } label: {
                RowLabel(icon: "location.fill", title: "天氣位置",
                         detail: model.state.weatherLatitude == nil ? "用目前位置設定" : "點一下重設")
            }
            .buttonStyle(.plain)

            Divider().padding(.leading, 40)

            HStack(spacing: 12) {
                SettingIcon("tshirt.fill")
                Text("穿衣體質")
                Spacer()
                Picker("穿衣體質", selection: Binding(
                    get: { model.state.heatTolerance },
                    set: { model.setHeatTolerance($0) }
                )) {
                    ForEach(HeatTolerance.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
            }
            .padding(.vertical, 4)

            Divider().padding(.leading, 40)

            HStack(spacing: 12) {
                SettingIcon("speaker.wave.2.fill")
                Toggle("起床語音播報", isOn: model.binding(\.wakeSpeechOn))
            }
            .padding(.vertical, 6)

            Divider().padding(.leading, 40)

            HStack(spacing: 12) {
                SettingIcon("key.fill")
                Text("氣象署授權碼")
                Spacer()
                SecureField("沒填用 Open-Meteo", text: model.binding(\.cwaKey))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
                    .onSubmit { model.updateWeather(reason: "授權碼", minInterval: 0) }
            }
            .padding(.vertical, 10)
        }
        .disabled(model.locked)
        .card()
    }
}

/// 設定列左邊的圖示
struct SettingIcon: View {
    let name: String
    init(_ name: String) { self.name = name }
    var body: some View {
        Image(systemName: name)
            .font(.body.weight(.semibold))
            .foregroundStyle(Color.wakeAccent)
            .frame(width: 28)
    }
}

// MARK: - 設定分頁

struct SettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var confirmRegenerate = false
    @State private var shownPasscode: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        MorningSettingsView()
                    } label: {
                        LabeledContent("起床到出門",
                                       value: model.state.morningEnabled ? (model.state.hasHome ? "開" : "未設定家") : "關")
                    }
                    NavigationLink {
                        SoundPickerView()
                    } label: {
                        LabeledContent("鬧鐘聲音", value: SoundLibrary.shared.title(for: model.state.alarmSound))
                    }
                    NavigationLink("進階設定與除錯") { AdvancedView() }
                    NavigationLink("記錄") { LogView() }
                }

                Group {
                    Section {
                        Picker("解鎖方式", selection: model.binding(\.unlockMethod)) {
                            Text("QR Code").tag(UnlockMethod.qr)
                            Text("NFC 標籤").tag(UnlockMethod.nfc)
                        }
                        HStack {
                            Text("解鎖位置")
                            Spacer()
                            TextField("客廳", text: model.binding(\.scanLocation))
                                .multilineTextAlignment(.trailing)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: 160)
                        }
                    } header: {
                        Text("解鎖")
                    } footer: {
                        Text("鬧鐘響時以這裡選的方式為主，另一種有設定的話也能用來解除（響鈴畫面有「改用」按鈕）。")
                    }

                    Section("QR Code") {
                        if model.state.qrToken == nil {
                            Button("產生我的 QR Code") {
                                model.generateQRToken()
                                model.showQRCode = true
                            }
                            Button("已經印好了？掃描恢復") { model.showQRScanner = true }
                        } else {
                            Button("顯示 QR Code（列印用）") { model.showQRCode = true }
                            Button("測試掃描") { model.showQRScanner = true }
                            Button("重新產生 QR Code", role: .destructive) { confirmRegenerate = true }
                        }
                    }

                    Section {
                        Button(model.scanning ? "感應中…" : "感應 NFC 測試") { model.startScan() }
                        Button("登錄新的 NFC 標籤") { model.startScan(register: true) }
                        ForEach(model.state.nfcWhitelist, id: \.self) { uid in
                            Text(uid).font(.caption.monospaced())
                        }
                        .onDelete { offsets in
                            offsets.map { model.state.nfcWhitelist[$0] }.forEach(model.removeTag)
                        }
                    } header: {
                        Text("NFC 標籤")
                    } footer: {
                        Text("左滑可刪除標籤。")
                    }

                    Section("引導使用模式") {
                        Button(model.state.guidedPasscode == nil ? "產生引導模式密碼" : "換一組引導模式密碼") {
                            shownPasscode = model.generateGuidedPasscode()
                        }
                    }

                    Section("睡前") {
                        Toggle("睡前提醒", isOn: Binding(
                            get: { model.state.bedtimeReminderOn },
                            set: { model.setBedtimeReminder(on: $0) }
                        ))
                        if model.state.bedtimeReminderOn {
                            DatePicker("提醒時間", selection: Binding(
                                get: { model.bedtimeDate },
                                set: { model.setBedtime($0) }
                            ), displayedComponents: .hourAndMinute)
                        }
                    }
                }
                .disabled(model.locked)
            }
            .scrollContentBackground(.hidden)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("設定")
            .alert("引導使用模式密碼", isPresented: Binding(get: { shownPasscode != nil }, set: { if !$0 { shownPasscode = nil } })) {
                Button("我已經設定好了") { shownPasscode = nil }
            } message: {
                Text("\(shownPasscode ?? "")\n\n到 設定 > 輔助使用 > 引導使用模式 > 密碼設定，改成這組（Face ID 要關）。不要背它，之後解除鬧鐘才看得到。")
            }
            .confirmationDialog("重新產生後，已經印出來的 QR Code 會失效。", isPresented: $confirmRegenerate, titleVisibility: .visible) {
                Button("重新產生", role: .destructive) {
                    model.generateQRToken()
                    model.showQRCode = true
                }
            }
        }
        .tint(.wakeAccent)
    }
}

// MARK: - 進階

struct AdvancedView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            Section {
                Button("30 秒後響") { model.arm(after: 30) }
                Button("2 分鐘後響（測鎖屏）") { model.arm(after: 120) }
            } header: {
                Text("快速測試")
            } footer: {
                Text("測試請在鎖屏或引導使用模式下進行；手機解鎖、螢幕亮著時，系統鬧鐘可能只震一下。")
            }

            UnlockSignalSection(locked: model.locked)

            Section("響鈴行為") {
                Toggle("App 警報聲（按鍵停不掉）", isOn: model.binding(\.sirenEnabled))
                Stepper("按停止後 \(model.state.rearmSeconds) 秒重響",
                        value: model.binding(\.rearmSeconds), in: 1...120)
                Stepper(model.state.refreshSeconds == 0 ? "刷新：關閉" : "響 \(model.state.refreshSeconds) 秒沒解除就換新的",
                        value: model.binding(\.refreshSeconds), in: 0...60)
                Stepper("掃描緩衝 \(model.state.bufferSeconds) 秒",
                        value: model.binding(\.bufferSeconds), in: 5...300, step: 5)
                Stepper("保底鬧鐘每 \(model.state.chainSeconds) 秒一顆",
                        value: model.binding(\.chainSeconds), in: 3...600, step: 1)
                Stepper("保底鬧鐘 \(model.state.chainCount) 顆",
                        value: model.binding(\.chainCount), in: 1...300)
                Toggle("按停止會重排", isOn: model.binding(\.stopRearmEnabled))
                Toggle("stopIntent 內呼叫 stop()", isOn: model.binding(\.callStopInIntent))
            }
            .disabled(model.locked)

            Section {
                Toggle("上膛後保持螢幕亮著", isOn: model.binding(\.keepScreenOn))
            } header: {
                Text("螢幕")
            } footer: {
                Text("開：螢幕不會自動熄滅（全黑畫面）。關：跟隨系統或引導使用模式的「螢幕自動鎖定」時間熄滅。夜間畫面一律全黑，點一下螢幕顯示資訊 8 秒。")
            }
            .disabled(model.locked)

            Section("狀態") {
                LabeledContent("階段", value: model.state.phase.title)
                LabeledContent("引導使用模式", value: model.guidedAccessOn ? "已開啟" : "未開啟")
                LabeledContent("背景保活", value: model.keepAliveRunning ? "執行中" : "未啟動")
                LabeledContent("按停止被重排", value: "\(model.state.rearmCount) 次")
                LabeledContent("鬧鐘權限", value: model.authState)
                LabeledContent("App Group", value: model.appGroupText)
                LabeledContent("憑證", value: model.profileText)
                LabeledContent("系統內鬧鐘", value: AlarmController.summary(model.alarms))
                LabeledContent("早晨階段", value: model.state.morning == nil ? "沒有進行" : "進行中")
                Button("重新整理") { model.refresh() }
            }

            Section {
                Button("全部取消並重置", role: .destructive) { model.resetAll() }
                    .disabled(model.locked)
            } footer: {
                Text(model.locked ? "上膛中不能重置，只能\(model.state.unlockMethod.actionText)解除。" : "測試時鬧鐘停不下來就按這裡。")
            }
        }
        .navigationTitle("進階")
        .toolbar(.visible, for: .navigationBar)
    }
}

// MARK: - 記錄

struct LogView: View {
    @State private var lines: [String] = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if lines.isEmpty {
                    Text("（空）").foregroundStyle(.secondary)
                }
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .navigationTitle("記錄")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: Log.fileURL)
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button("清除", role: .destructive) {
                    Log.clear()
                    load()
                }
                Spacer()
                Button("重新載入") { load() }
            }
        }
        .onAppear(perform: load)
    }

    private func load() {
        lines = Log.tailLines(400)
    }
}
