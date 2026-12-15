@testable import StatusBarCore
import XCTest

final class PolicyTests: XCTestCase {
    let microphone = AudioDevice(id: 1, key: .init(uid: "mic", source: nil), name: "内置麦克风",
        kind: "内置", inputChannels: 1, outputChannels: 0, rate: 44100, bufferFrames: 512, rejection: nil)
    func output(_ id: UInt32 = 2, uid: String = "headphone", source: UInt32? = nil, rejected: Bool = false) -> AudioDevice {
        .init(id: id, key: .init(uid: uid, source: source), name: "耳机", kind: "蓝牙",
              inputChannels: 0, outputChannels: 2, rate: 48000, bufferFrames: 512,
              rejection: rejected ? "内置扬声器不允许" : nil)
    }
    func preferences(_ device: AudioDevice) -> HearingPreferences {
        var p = HearingPreferences(); p.enabled = true
        p.allowed = [.init(key: device.key, name: device.name, kind: device.kind)]
        return p
    }
    func decide(_ p: HearingPreferences, _ outputs: [AudioDevice], current: UInt32 = 2,
                authorized: Bool = true, asleep: Bool = false, calibrating: Bool = false) -> RouteDecision {
        RoutePolicy.decide(p, catalog: .init(input: microphone, outputs: outputs, defaultOutputID: current),
                           authorized: authorized, sleeping: asleep, calibrating: calibrating)
    }
    func testMasterOffOverridesAllowedRoute() {
        let d = output(); var p = preferences(d); p.enabled = false
        XCTAssertEqual(decide(p, [d]), .stopped(.disabled))
    }
    func testAllowedCurrentRouteStarts() {
        let d = output()
        XCTAssertEqual(decide(preferences(d), [d]), .run(.init(input: microphone, output: d)))
    }
    func testDoesNotFallbackToAnotherAllowedDevice() {
        let allowed = output(3, uid: "other"), current = output()
        XCTAssertEqual(decide(preferences(allowed), [allowed, current]), .stopped(.notAllowed("耳机")))
    }
    func testSpeakerStillRejectedWhenPersistedInAllowlist() {
        let d = output(rejected: true)
        XCTAssertEqual(decide(preferences(d), [d]), .stopped(.unsupported("内置扬声器不允许")))
    }
    func testReconnectionUsesUIDNotTransientObjectID() {
        let old = output(2), reconnected = output(19)
        XCTAssertEqual(decide(preferences(old), [reconnected], current: 19),
                       .run(.init(input: microphone, output: reconnected)))
    }
    func testSameNameWithNewUIDIsNotTrusted() {
        XCTAssertEqual(decide(preferences(output(uid: "old")), [output(uid: "new")]), .stopped(.notAllowed("耳机")))
    }
    func testDifferentPortDoesNotInheritTrust() {
        XCTAssertEqual(decide(preferences(output(source: 1)), [output(source: 2)]), .stopped(.notAllowed("耳机")))
    }
    func testManualRouteWhileAutomaticIsOffRequiresPermissionAndAllowedOutput() {
        let device = output()
        var prefs = preferences(device)
        prefs.enabled = false
        let catalog = DeviceCatalog(input: microphone, outputs: [device], defaultOutputID: device.id)
        func route(holding: Bool, authorized: Bool = true, sleeping: Bool = false) -> RouteDecision {
            RoutePolicy.decide(prefs, catalog: catalog, authorized: authorized, sleeping: sleeping,
                               calibrating: false, manual: holding)
        }
        XCTAssertEqual(route(holding: false), .stopped(.disabled))
        XCTAssertEqual(route(holding: true), .run(.init(input: microphone, output: device)))
        XCTAssertEqual(route(holding: true, authorized: false), .stopped(.permission))
        XCTAssertEqual(route(holding: true, sleeping: true), .stopped(.sleeping))
        prefs.allowed = []
        XCTAssertEqual(route(holding: true), .stopped(.notAllowed(device.name)))
    }

    func testCalibrationCapturesOnlyAndDoesNotRequireOutput() {
        XCTAssertEqual(decide(HearingPreferences(), [], current: 0, calibrating: true),
                       .run(.init(input: microphone, output: nil)))
    }
    func testCalibrationStillRequiresPermissionAndWake() {
        XCTAssertEqual(decide(HearingPreferences(), [], authorized: false, calibrating: true), .stopped(.permission))
        XCTAssertEqual(decide(HearingPreferences(), [], asleep: true, calibrating: true), .stopped(.sleeping))
    }
    func testNoMicrophoneDoesNotSelectAlternativeInput() {
        XCTAssertEqual(RoutePolicy.decide(preferences(output()), catalog: .init(input: nil, outputs: [output()], defaultOutputID: 2),
            authorized: true, sleeping: false, calibrating: false), .stopped(.noMicrophone))
    }
    func testPersistenceRoundtripAndDeduplication() throws {
        var p = preferences(output()); p.allowed += p.allowed
        p.thresholdDB = -100; p.gainDB = 40; p.holdSeconds = -1
        p.normalize()
        XCTAssertEqual(p.allowed.count, 1)
        XCTAssertEqual(p.thresholdDB, 3); XCTAssertEqual(p.gainDB, 36); XCTAssertEqual(p.holdSeconds, 0.2)
        XCTAssertEqual(try JSONDecoder().decode(HearingPreferences.self, from: JSONEncoder().encode(p)), p)
    }
    func testUpgradeKeepsAudioParametersAndDefaultsInputTimingOff() throws {
        let old = Data(#"{"enabled":true,"thresholdDB":19,"gainDB":28,"noiseReductionDB":24,"holdSeconds":0.7,"allowed":[]}"#.utf8)
        var p = try JSONDecoder().decode(HearingPreferences.self, from: old)
        XCTAssertFalse(p.inputAssistance)
        XCTAssertEqual(p.mediaVolumePosition, 100)
        XCTAssertEqual([p.thresholdDB,p.gainDB,p.noiseReductionDB,p.holdSeconds],[19,28,24,0.7])
        p.inputAssistance = true
        p.mediaVolumePosition = 20
        XCTAssertEqual(try JSONDecoder().decode(HearingPreferences.self, from: JSONEncoder().encode(p)), p)
    }
    func testMediaVolumeScaleAndBounds() {
        XCTAssertEqual(MediaVolumeScale.retainedPercent(at: 0), 0)
        XCTAssertEqual(MediaVolumeScale.retainedPercent(at: 1), 0.0001, accuracy: 1e-12)
        XCTAssertEqual(MediaVolumeScale.retainedPercent(at: 50), 12.5)
        XCTAssertEqual(MediaVolumeScale.retainedPercent(at: 100), 100)
        for step in 1...100 {
            XCTAssertGreaterThan(MediaVolumeScale.retainedPercent(at: Double(step)),
                                 MediaVolumeScale.retainedPercent(at: Double(step - 1)))
        }
        var p = HearingPreferences()
        for (value, expected) in [(-10.0, 0.0), (101, 100), (.nan, 100)] {
            p.mediaVolumePosition = value
            p.normalize()
            XCTAssertEqual(p.mediaVolumePosition, expected)
        }
    }

    func testLegacyMediaVolumeKeepsItsLevelAcrossMigrationAndSave() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        for retained in 0...100 {
            let old = Data("""
                {"enabled":true,"thresholdDB":9,"gainDB":6,"noiseReductionDB":12,"holdSeconds":1,"allowed":[],"mediaVolumePercent":\(retained)}
                """.utf8)
            let preferences = try decoder.decode(HearingPreferences.self, from: old)
            XCTAssertEqual(MediaVolumeScale.retainedPercent(at: preferences.mediaVolumePosition),
                           Double(retained), accuracy: 1e-10)
            let saved = try encoder.encode(preferences)
            XCTAssertEqual(try decoder.decode(HearingPreferences.self, from: saved), preferences)
        }
    }
    func testRecommendationsRemainDistinctAndBounded() {
        for normal in [-100.0, 6, 9, 27, 100] {
            let values = Calibration.recommendations(normal: normal).map(\.value)
            XCTAssertEqual(values.count, 3)
            XCTAssertEqual(values[1] - values[0], 3)
            XCTAssertEqual(values[2] - values[1], 3)
            XCTAssertGreaterThanOrEqual(values[0], 3)
            XCTAssertLessThanOrEqual(values[2], 30)
        }
        XCTAssertTrue(Calibration.recommendations(normal: .nan).isEmpty)
    }
    func testNewParametersNormalizeNonfiniteAndOutOfRangeValues() {
        var p = HearingPreferences(); p.thresholdDB = .nan; p.noiseReductionDB = .infinity
        p.normalize()
        XCTAssertEqual(p.thresholdDB, 9); XCTAssertEqual(p.noiseReductionDB, 12)
        p.noiseReductionDB = -1; p.thresholdDB = 100; p.normalize()
        XCTAssertEqual(p.noiseReductionDB, 0); XCTAssertEqual(p.thresholdDB, 30)
    }
    func testExtendedReductionPreservesSavedSettingsAndClampsMaximum() throws {
        var p = preferences(output()); p.gainDB = 30; p.holdSeconds = 0.6
        for value in [0.0,12,18,24,30] {
            p.noiseReductionDB = value; p.normalize()
            let restored = try JSONDecoder().decode(HearingPreferences.self, from: JSONEncoder().encode(p))
            XCTAssertEqual(restored, p); XCTAssertEqual(restored.noiseReductionDB, value)
            XCTAssertEqual(restored.gainDB, 30); XCTAssertEqual(restored.holdSeconds, 0.6)
        }
        p.noiseReductionDB = 300; p.normalize(); XCTAssertEqual(p.noiseReductionDB, 30)
        XCTAssertEqual(HearingPreferences().noiseReductionDB, 12)
    }
}
