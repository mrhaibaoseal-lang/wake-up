import CoreLocation
import XCTest
@testable import WakeUp

/// 純邏輯測試：不碰 AlarmKit、定位、通知，只測輸入 → 輸出。
/// 這些測試鎖住「出門判斷」與「舊資料相容」的現有行為：改到這些結果代表行為變了，要先確認是故意的。
@MainActor
final class HomeCheckTests: XCTestCase {
    // 隨便選的測試座標（不是使用者的家）
    private let homeLat = 25.0
    private let homeLon = 121.5

    private func state(radius: Int = 120, floorCheck: Bool = true, dropMeters: Int = 8, home: Bool = true) -> PoCState {
        var s = PoCState()
        if home {
            s.homeLatitude = homeLat
            s.homeLongitude = homeLon
        }
        s.homeRadius = radius
        s.floorCheckEnabled = floorCheck
        s.floorDropMeters = dropMeters
        return s
    }

    /// 從家往北 meters 公尺的定位（緯度 1 度約 111 公里）
    private func location(north meters: Double, accuracy: Double, age: TimeInterval = 0) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: homeLat + meters / 111_000, longitude: homeLon),
                   altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: -1,
                   timestamp: Date().addingTimeInterval(-age))
    }

    /// 基準氣壓 100 kPa 時，往下 meters 公尺的氣壓（heightChange 的反函數）
    private func pressure(down meters: Double, baseline: Double = 100) -> Double {
        baseline * pow(1 + meters / 44_330, 1 / 0.190_263)
    }

    func testNoHomeIsUnknown() {
        let r = HomeCheck.evaluate(state(home: false), location: location(north: 0, accuracy: 10), pressure: nil, baseline: nil)
        XCTAssertEqual(r.status, .unknown)
    }

    func testNoLocationIsUnknown() {
        let r = HomeCheck.evaluate(state(), location: nil, pressure: nil, baseline: nil)
        XCTAssertEqual(r.status, .unknown)
    }

    func testInvalidAccuracyIsUnknown() {
        let r = HomeCheck.evaluate(state(), location: location(north: 0, accuracy: -1), pressure: nil, baseline: nil)
        XCTAssertEqual(r.status, .unknown)
    }

    func testCloseWithGoodAccuracyIsHome() {
        let r = HomeCheck.evaluate(state(), location: location(north: 30, accuracy: 20), pressure: nil, baseline: nil)
        XCTAssertEqual(r.status, .home)
    }

    func testPoorAccuracyInsideRadiusIsUnknown() {
        // 精度要好過 100 m 才算確定在家
        let r = HomeCheck.evaluate(state(), location: location(north: 30, accuracy: 150), pressure: nil, baseline: nil)
        XCTAssertEqual(r.status, .unknown)
    }

    func testStaleLocationIsUnknown() {
        // 超過 60 秒沒更新就當作不確定（就算位置在家裡）
        let r = HomeCheck.evaluate(state(), location: location(north: 0, accuracy: 10, age: 120), pressure: nil, baseline: nil)
        XCTAssertEqual(r.status, .unknown)
    }

    func testFarAwayIsAway() {
        let r = HomeCheck.evaluate(state(), location: location(north: 500, accuracy: 30), pressure: nil, baseline: nil)
        XCTAssertEqual(r.status, .away)
    }

    func testOutsideRadiusButWithinAccuracyIsNotAway() {
        // 距離 200 m、精度 ±100 m：可能還在半徑 120 m 內，不能算離家，也不能算在家
        let r = HomeCheck.evaluate(state(), location: location(north: 200, accuracy: 100), pressure: nil, baseline: nil)
        XCTAssertEqual(r.status, .unknown)
    }

    func testVeryPoorAccuracyFarAwayIsNotAway() {
        // 精度差過 300 m 時不判斷離家
        let r = HomeCheck.evaluate(state(), location: location(north: 2_000, accuracy: 400), pressure: nil, baseline: nil)
        XCTAssertEqual(r.status, .unknown)
    }

    func testFloorDropIsDownstairs() {
        let base = 100.0
        let r = HomeCheck.evaluate(state(), location: location(north: 10, accuracy: 20),
                                   pressure: pressure(down: 10, baseline: base), baseline: base)
        XCTAssertEqual(r.status, .downstairs)
    }

    func testSmallFloorDropStaysHome() {
        let base = 100.0
        let r = HomeCheck.evaluate(state(), location: location(north: 10, accuracy: 20),
                                   pressure: pressure(down: 2, baseline: base), baseline: base)
        XCTAssertEqual(r.status, .home)
    }

    func testFloorCheckOffIgnoresPressure() {
        let base = 100.0
        let r = HomeCheck.evaluate(state(floorCheck: false), location: location(north: 10, accuracy: 20),
                                   pressure: pressure(down: 20, baseline: base), baseline: base)
        XCTAssertEqual(r.status, .home)
    }

    func testMissingBaselineIgnoresPressure() {
        let r = HomeCheck.evaluate(state(), location: location(north: 10, accuracy: 20),
                                   pressure: pressure(down: 20), baseline: nil)
        XCTAssertEqual(r.status, .home)
    }

    func testAwayWinsOverDownstairs() {
        let base = 100.0
        let r = HomeCheck.evaluate(state(), location: location(north: 800, accuracy: 30),
                                   pressure: pressure(down: 20, baseline: base), baseline: base)
        XCTAssertEqual(r.status, .away)
    }

    func testHeightChangeSign() {
        // 往下走氣壓變高，heightChange 是負的
        XCTAssertLessThan(AltitudeService.heightChange(from: 100, to: pressure(down: 10)), -9.5)
        XCTAssertEqual(AltitudeService.heightChange(from: 100, to: 100), 0, accuracy: 0.0001)
    }
}

@MainActor
final class PoCStateDecodingTests: XCTestCase {
    private func decode(_ json: String) throws -> PoCState {
        try JSONDecoder().decode(PoCState.self, from: Data(json.utf8))
    }

    func testEmptyObjectUsesDefaults() throws {
        let s = try decode("{}")
        let d = PoCState()
        XCTAssertEqual(s.phase, .idle)
        XCTAssertEqual(s.alarmSound, d.alarmSound)
        XCTAssertEqual(s.morningEnabled, d.morningEnabled)
        XCTAssertEqual(s.homeRadius, d.homeRadius)
        XCTAssertNil(s.morning)
        XCTAssertNil(s.homeLatitude)
        XCTAssertNil(s.weatherLatitude)
    }

    /// 合併前（只有鬧鐘、還沒有早晨階段／鈴聲選單／天氣）的 state.json 要讀得進來，白名單和 QR 不能掉
    func testOldStateKeepsWhitelistAndToken() throws {
        let json = """
        {"phase":"armed","nfcWhitelist":["04A1B2C3"],"qrToken":"WAKEUP-TEST","customSound":true,
         "rearmSeconds":3,"scanLocation":"廚房","bufferSeconds":20}
        """
        let s = try decode(json)
        XCTAssertEqual(s.phase, .armed)
        XCTAssertEqual(s.nfcWhitelist, ["04A1B2C3"])
        XCTAssertEqual(s.qrToken, "WAKEUP-TEST")
        XCTAssertEqual(s.rearmSeconds, 3)
        XCTAssertEqual(s.scanLocation, "廚房")
        XCTAssertEqual(s.alarmSound, AlarmSound.defaultChoice)
        XCTAssertTrue(s.morningEnabled)
        XCTAssertNil(s.morning)
    }

    func testLegacyCustomSoundOffMeansSystemDefault() throws {
        let s = try decode(#"{"customSound":false}"#)
        XCTAssertEqual(s.alarmSound, AlarmSound.systemDefault)
    }

    func testNewAlarmSoundWinsOverLegacyFlag() throws {
        let s = try decode(#"{"customSound":false,"alarmSound":"wake_klaxon.wav"}"#)
        XCTAssertEqual(s.alarmSound, "wake_klaxon.wav")
    }

    func testBrokenMorningSessionIsDropped() throws {
        // 早晨階段資料壞掉時丟掉那一段，其他設定照讀
        let s = try decode(#"{"qrToken":"WAKEUP-TEST","morning":{"oops":1}}"#)
        XCTAssertNil(s.morning)
        XCTAssertEqual(s.qrToken, "WAKEUP-TEST")
    }

    func testRoundTripKeepsMorningSession() throws {
        var s = PoCState()
        s.homeLatitude = 25
        s.homeLongitude = 121.5
        s.departMinutes = 8 * 60
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        s.morning = MorningSession(startedAt: now, baseDepartAt: now.addingTimeInterval(1800),
                                   nextCheckAt: now.addingTimeInterval(600),
                                   intervalSeconds: 600, responseSeconds: 90, lateCapMinutes: 30, isTest: false)
        let data = try JSONEncoder().encode(s)
        let back = try JSONDecoder().decode(PoCState.self, from: data)
        XCTAssertEqual(back.morning?.baseDepartAt, now.addingTimeInterval(1800))
        XCTAssertEqual(back.morning?.responseSeconds, 90)
        XCTAssertEqual(back.departMinutes, 8 * 60)
        XCTAssertTrue(back.hasHome)
    }

    func testMissionPending() {
        XCTAssertTrue(Phase.armed.missionPending)
        XCTAssertTrue(Phase.buffer.missionPending)
        XCTAssertFalse(Phase.idle.missionPending)
        XCTAssertFalse(Phase.verified.missionPending)
    }
}

@MainActor
final class DepartureTests: XCTestCase {
    private let calendar = Calendar.current

    private func date(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    func testNoChosenTimeUsesOffset() {
        var s = PoCState()
        s.departMinutes = nil
        s.departOffsetMinutes = 30
        XCTAssertEqual(s.departure(after: date(14, 7, 0)), date(14, 7, 30))
    }

    func testChosenTimeSameMorning() {
        var s = PoCState()
        s.departMinutes = 8 * 60 + 10
        XCTAssertEqual(s.departure(after: date(14, 7, 0)), date(14, 8, 10))
    }

    func testChosenTimeAfterMidnight() {
        var s = PoCState()
        s.departMinutes = 30
        XCTAssertEqual(s.departure(after: date(14, 23, 50)), date(15, 0, 30))
    }

    func testChosenTimeEqualToAlarmIsNextDay() {
        // 現有行為：出門時間跟鬧鐘同一分鐘時，取「之後」的下一次，也就是隔天
        var s = PoCState()
        s.departMinutes = 7 * 60
        XCTAssertEqual(s.departure(after: date(14, 7, 0)), date(15, 7, 0))
    }
}

@MainActor
final class NextOccurrenceTests: XCTestCase {
    private func clock(_ offset: TimeInterval) -> Date { Date().addingTimeInterval(offset) }

    private func assertSameMinute(_ a: Date, _ b: Date, file: StaticString = #filePath, line: UInt = #line) {
        let c = Calendar.current
        XCTAssertEqual(c.component(.hour, from: a), c.component(.hour, from: b), file: file, line: line)
        XCTAssertEqual(c.component(.minute, from: a), c.component(.minute, from: b), file: file, line: line)
        XCTAssertEqual(c.component(.second, from: a), 0, file: file, line: line)
    }

    func testLaterTodayIsWithinTheHour() {
        let target = clock(10 * 60)
        let next = AppModel.nextOccurrence(of: target)
        assertSameMinute(next, target)
        let wait = next.timeIntervalSinceNow
        XCTAssertGreaterThan(wait, 8 * 60)
        XCTAssertLessThan(wait, 11 * 60)
    }

    func testEarlierTimeRollsToTomorrow() {
        let target = clock(-10 * 60)
        let next = AppModel.nextOccurrence(of: target)
        assertSameMinute(next, target)
        let wait = next.timeIntervalSinceNow
        XCTAssertGreaterThan(wait, 23 * 3600)
        XCTAssertLessThanOrEqual(wait, 24 * 3600)
    }

    func testAlwaysInTheFutureWithinADay() {
        for minutes in stride(from: -1440, through: 1440, by: 97) {
            let next = AppModel.nextOccurrence(of: clock(TimeInterval(minutes * 60)))
            XCTAssertGreaterThan(next.timeIntervalSinceNow, 0)
            XCTAssertLessThanOrEqual(next.timeIntervalSinceNow, 24 * 3600 + 5)
        }
    }
}
