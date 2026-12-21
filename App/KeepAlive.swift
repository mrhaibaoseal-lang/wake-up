import AVFoundation
import AudioToolbox

/// 上膛期間在背景播放無聲音軌，讓 App 整晚保持執行；
/// 鬧鐘時間到之後，由 App 自己播警報聲（實體按鍵只能停掉 AlarmKit 的聲音，停不掉這個）。
/// 失敗時只是退回 AlarmKit 本身的行為（不會讓鬧鐘不響）。
final class KeepAlive {
    static let shared = KeepAlive()

    private var engine = AVAudioEngine()
    private var silence = AVAudioPlayerNode()
    private var siren = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private var configured = false
    private var wanted = false
    private(set) var sirenOn = false
    private var lastFailureLog = Date.distantPast
    private var vibrator: Task<Void, Never>?
    private var sirenCache: (choice: String, buffer: AVAudioPCMBuffer)?

    var running: Bool { wanted && engine.isRunning }

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            self?.handleInterruption(note)
        }
        center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Log.write("⚠️ 保活：音訊服務重設")
            self?.rebuildEngine()
            self?.ensureRunning()
        }
    }

    func start() {
        if !wanted { Log.write("🔈 保活啟動") }
        wanted = true
        ensureRunning()
    }

    func stop() {
        guard wanted else { return }
        wanted = false
        sirenOn = false
        siren.stop()
        setVibration(false)
        silence.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        Log.write("🔇 保活停止")
    }

    /// 音訊服務重設後，舊的引擎和節點都不能再用，要整組換新
    private func rebuildEngine() {
        engine = AVAudioEngine()
        silence = AVAudioPlayerNode()
        siren = AVAudioPlayerNode()
        configured = false
    }

    /// 每幾秒呼叫一次：引擎被中斷就重新啟動
    func ensureRunning() {
        guard wanted else { return }
        guard !engine.isRunning || !silence.isPlaying else {
            // 引擎正常但警報聲自己停了：補播
            if sirenOn && !siren.isPlaying {
                Log.write("🚨 警報聲中斷，重新播放")
                playSiren()
            }
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)
            if !configured {
                engine.attach(silence)
                engine.attach(siren)
                engine.connect(silence, to: engine.mainMixerNode, format: format)
                engine.connect(siren, to: engine.mainMixerNode, format: format)
                configured = true
            }
            if !engine.isRunning { try engine.start() }
            silence.stop()
            silence.scheduleBuffer(makeBuffer(siren: false), at: nil, options: .loops)
            silence.play()
            if sirenOn { playSiren() }
            Log.write("🔈 音訊引擎已（重新）啟動")
        } catch {
            if Date().timeIntervalSince(lastFailureLog) > 20 {
                lastFailureLog = Date()
                Log.write("❌ 音訊引擎啟動失敗：\(error.localizedDescription)")
            }
        }
    }

    func setSiren(_ on: Bool) {
        guard on != sirenOn else { return }
        sirenOn = on
        if on {
            Log.write("🚨 App 警報聲開始")
            if engine.isRunning { playSiren() }
        } else {
            Log.write("🚨 App 警報聲停止")
            siren.stop()
        }
        setVibration(on)
    }

    /// 警報聲響的時候一起連續震動（App 在前景時最有效，引導使用模式下 App 一直在前景）
    private func setVibration(_ on: Bool) {
        vibrator?.cancel()
        vibrator = nil
        guard on else { return }
        vibrator = Task {
            while !Task.isCancelled {
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                try? await Task.sleep(for: .milliseconds(900))
            }
        }
    }

    /// 跟系統鬧鐘用同一個音檔（設定裡選的那個）；讀不到就用程式產生的方波
    private func sirenBuffer() -> AVAudioPCMBuffer {
        let choice = Store.load().alarmSound
        if let cache = sirenCache, cache.choice == choice { return cache.buffer }
        let buffer = loadSirenFile(choice) ?? makeBuffer(siren: true)
        sirenCache = (choice, buffer)
        return buffer
    }

    private func playSiren() {
        siren.stop()
        siren.scheduleBuffer(sirenBuffer(), at: nil, options: .loops)
        siren.play()
    }

    private func loadSirenFile(_ choice: String) -> AVAudioPCMBuffer? {
        guard let url = SoundLibrary.fileURL(for: choice),
              let file = try? AVAudioFile(forReading: url),
              file.processingFormat.sampleRate == format.sampleRate,
              file.processingFormat.channelCount == format.channelCount,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))
        else {
            Log.write("⚠️ 讀不到警報音檔，改用內建方波")
            return nil
        }
        do {
            try file.read(into: buffer)
            return buffer
        } catch {
            Log.write("⚠️ 警報音檔讀取失敗：\(error.localizedDescription)")
            return nil
        }
    }

    /// 1 秒的緩衝：無聲，或 1000Hz / 1500Hz 交替的方波警報
    private func makeBuffer(siren: Bool) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(format.sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let data = buffer.floatChannelData![0]
        for i in 0..<Int(frames) {
            if siren {
                let t = Double(i) / format.sampleRate
                let freq = t < 0.5 ? 1000.0 : 1500.0
                data[i] = sin(2 * .pi * freq * t) >= 0 ? 0.9 : -0.9
            } else {
                data[i] = 0
            }
        }
        return buffer
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            Log.write("⚠️ 音訊被中斷（鬧鐘、來電或其他 App），立刻嘗試恢復")
            ensureRunning()
        case .ended:
            Log.write("音訊中斷結束")
            ensureRunning()
        @unknown default:
            break
        }
    }
}
