import AppKit
import XCTest
@testable import StatusBarCore

@MainActor
private final class AudioMenuObserver: NSObject {
    var onOpen: ((NSMenu) -> Void)?
    @objc func didOpen(_ notification: Notification) {
        if let menu = notification.object as? NSMenu { onOpen?(menu) }
    }
}

@MainActor
final class AudioRouteFeedbackTests: XCTestCase {
    private let speakers = DefaultAudioRoute(id: 1, key: .init(uid: "speakers", source: nil),
                                            name: "扬声器")
    private let headphones = DefaultAudioRoute(id: 2, key: .init(uid: "airpods", source: 1),
                                              name: "AirPods")
    private let mic = DefaultAudioRoute(id: 3, key: .init(uid: "airpods-mic", source: nil),
                                       name: "AirPods")

    func testAudioCardOpensDirectionalMenusFromHoverAndRejectsMissingDevice() async throws {
        let devices = DefaultAudioDevices()
        let model = SystemStatusController(url: try temporaryDirectory().appending(path: "system.json"), audioDevices: devices)
        XCTAssertTrue(model.change { $0.enabled = true; $0.hidden = Set(ResourceModule.allCases.filter { $0 != .audio }) })
        let screen = try XCTUnwrap(NSScreen.main)
        let content = model.panelContent
        let anchor = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY, width: 30, height: 22)
        let panel = try XCTUnwrap(content.show(anchor, screen, false))
        panel.orderFrontRegardless()
        defer { content.close() }
        let chrome = try XCTUnwrap(panel.contentView as? PanelChrome)
        for direction: AudioRouteDirection in [.input, .output] {
            func button() -> NSButton? {
                view(chrome) { (b: NSButton) in b.accessibilityLabel() == "选择" + direction.title + "设备" }
            }
            try await waitUntil {
                chrome.layoutSubtreeIfNeeded()
                return (button()?.bounds.width ?? 0) > 100
            }
            let row = try XCTUnwrap(button())
            XCTAssertGreaterThan(row.bounds.width, 100)
            let edge = row.convert(NSPoint(x: row.bounds.maxX - 3, y: row.bounds.midY), to: chrome.superview)
            XCTAssertTrue(chrome.hitTest(edge, primaryClick: true) === row)
            let choices = devices.choices(for: direction)
            let currentID = devices.currentID(for: direction)
            var opened = false
            let center = NotificationCenter.default
            let observer = AudioMenuObserver()
            observer.onOpen = { menu in
                opened = true
                XCTAssertTrue(panel.protectsInteraction())
                XCTAssertEqual(menu.items.filter(\.isEnabled).map(\.title), choices.map(\.name))
                XCTAssertEqual(menu.items.filter { $0.state == .on }.map(\.title), choices.filter { $0.id == currentID }.map(\.name))
                RunLoop.main.perform(inModes: [.eventTracking]) {
                    MainActor.assumeIsolated { model.audioMenuTracking.cancel() }
                }
            }
            center.addObserver(observer, selector: #selector(AudioMenuObserver.didOpen(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
            // Also ends tracking if a platform fails to post its menu notification.
            let timeout = Timer(timeInterval: 2, repeats: false) { _ in MainActor.assumeIsolated { model.audioMenuTracking.cancel() } }
            RunLoop.main.add(timeout, forMode: .common)
            row.performClick(nil)
            timeout.invalidate()
            center.removeObserver(observer)
            XCTAssertTrue(opened)
            XCTAssertTrue(panel.isVisible)
            XCTAssertFalse(panel.protectsInteraction())
            let missing = DefaultAudioRoute(id: UInt32.max, key: .init(uid: UUID().uuidString, source: nil), name: "已断开")
            XCTAssertFalse(devices.select(missing, for: direction))
            XCTAssertEqual(devices.currentID(for: direction), currentID)
        }
    }

    func testCoalescesInputAndOutputAndUsesFinalRoute() async throws {
        var notices: [AudioRouteChange] = []
        let feedback = AudioRouteFeedback { notices.append($0) }
        feedback.setEnabled(true)
        feedback.receive(.init(output: speakers))
        XCTAssertTrue(notices.isEmpty)
        feedback.receive(.init(output: headphones))
        feedback.receive(.init(input: mic, output: headphones))
        try await waitUntil { notices.count == 1 }
        XCTAssertEqual(notices[0], .init(input: mic, output: headphones))
        let rows = notices[0].rows { _ in .enabled }
        XCTAssertEqual(rows.map { $0.direction.symbol }, ["speaker.wave.2.fill", "mic.fill"])
        XCTAssertEqual(rows.map(\.announcement), ["输出设备切换为AirPods，音量微调已开启", "输入设备切换为AirPods"])
        for state: VolumeKeyFeedbackState in [.standard, .starting, .permission, .unavailable] {
            XCTAssertFalse(notices[0].rows { _ in state }.contains(where: \.fineVolume))
        }

        feedback.receive(.init(input: mic, output: speakers))
        feedback.receive(.init(input: mic, output: headphones))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(notices.count, 1)

        let sameName = DefaultAudioRoute(id: 4, key: .init(uid: "other-mic", source: nil),
                                        name: mic.name)
        feedback.receive(.init(input: sameName, output: headphones))
        try await waitUntil { notices.count == 2 }
        XCTAssertEqual(notices[1], .init(input: sameName))
    }

    func testSleepGapsAndReenableBaseline() async throws {
        var notices: [AudioRouteChange] = []
        let feedback = AudioRouteFeedback { notices.append($0) }
        feedback.setEnabled(true)
        feedback.receive(.init(output: speakers))
        feedback.suspend()
        feedback.receive(.init(output: headphones))
        feedback.receive(.init())
        feedback.resume()
        let renamed = DefaultAudioRoute(id: 8, key: speakers.key, name: "改名扬声器")
        feedback.receive(.init(output: renamed))
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertTrue(notices.isEmpty)

        feedback.receive(.init(output: headphones))
        feedback.setEnabled(false)
        feedback.setEnabled(true)
        feedback.receive(.init(output: headphones))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(notices.isEmpty)
        let otherSource = DefaultAudioRoute(id: headphones.id, key: .init(uid: headphones.key.uid, source: 2),
                                           name: headphones.name)
        feedback.receive(.init(output: otherSource))
        try await waitUntil { notices.count == 1 }
        XCTAssertEqual(notices[0].output, otherSource)
    }

    func testAudioToastUsesAllScreensAfterOperationAndUpdatesInPlace() async throws {
        let primary = try XCTUnwrap(NSScreen.screens.first)
        let toast = OperationToast()
        defer { toast.hide() }
        let key = NSApplication.shared.keyWindow
        var state: VolumeKeyFeedbackState = .starting
        let output = DefaultAudioRoute(id: 4, key: .init(uid: "long", source: nil),
                                       name: String(repeating: "外置蓝牙音频设备", count: 9))
        let change = AudioRouteChange(input: mic, output: output)
        toast.show("已收藏", on: primary)
        toast.showAudio { change.rows { _ in state } }
        XCTAssertEqual(visible.count, 1)
        XCTAssertTrue(hasLabel("已收藏", in: try XCTUnwrap(visible.first)))
        try await waitUntil(timeout: .seconds(3)) { self.visible.count == NSScreen.screens.count &&
            self.visible.allSatisfy { self.hasLabel("输出设备切换为", in: $0) && !self.hasLabel("音量微调", in: $0) } }
        let panels = visible
        for screen in NSScreen.screens {
            let panel = try XCTUnwrap(panels.first {
                abs($0.frame.midX - screen.frame.midX) < 1 && abs($0.frame.midY - screen.frame.midY) < 1
            })
            XCTAssertTrue(panel.ignoresMouseEvents)
            XCTAssertTrue(hasLabel(mic.name, in: panel))
            XCTAssertTrue(hasLabel(output.name, in: panel))
        }
        state = .enabled
        toast.updateAudio()
        XCTAssertEqual(Set(panels.map(ObjectIdentifier.init)), Set(visible.map(ObjectIdentifier.init)))
        XCTAssertTrue(visible.allSatisfy { hasLabel("音量微调", in: $0) })
        for panel in panels {
            let fields = try XCTUnwrap(panel.contentView).subviews.compactMap { $0 as? NSTextField }
            let name = try XCTUnwrap(fields.first { $0.stringValue == output.name })
            let input = try XCTUnwrap(fields.first { $0.stringValue == mic.name })
            let marker = try XCTUnwrap(fields.first { $0.stringValue == "音量微调" })
            for direction in [FeedbackRow.Direction.input, .output] {
                let label = try XCTUnwrap(fields.first { $0.stringValue == direction.label })
                let phrase = label.attributedStringValue
                for i in 0..<phrase.length {
                    let font = try XCTUnwrap(phrase.attribute(.font, at: i, effectiveRange: nil) as? NSFont)
                    let underline = phrase.attribute(.underlineStyle, at: i, effectiveRange: nil) as? Int
                    let emphasized = i < direction.deviceLabel.utf16.count
                    XCTAssertEqual(NSFontManager.shared.traits(of: font).contains(.boldFontMask), emphasized)
                    XCTAssertEqual(underline == NSUnderlineStyle.single.rawValue, emphasized)
                }
            }
            let check = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSImageView }
                .first { $0.contentTintColor == .systemGreen })
            XCTAssertEqual(name.frame.minX, input.frame.minX)
            XCTAssertGreaterThanOrEqual(marker.frame.minX - input.frame.maxX, 18)
            XCTAssertEqual(marker.frame.midY, check.frame.midY, accuracy: 1)
        }
        XCTAssertTrue(NSApp.keyWindow === key)
        let shown = ContinuousClock.now
        try await waitUntil(timeout: .seconds(6)) { self.visible.isEmpty }
        XCTAssertGreaterThan(shown.duration(to: .now), .seconds(4))
    }

    func testDeviceNameExpandsBeforeWrapping() throws {
        let toast = OperationToast()
        defer { toast.hide() }
        let short = "耳机"
        let medium = "工作室 USB 音频接口麦克风 · 较长设备名称验证"
        let long = String(repeating: "工作室音频接口", count: 20)

        func showName(_ name: String) throws -> (panel: NSWindow, field: NSTextField) {
            toast.showAudio { [.init(direction: .output, device: name, fineVolume: true)] }
            let panel = try XCTUnwrap(visible.max { $0.frame.width < $1.frame.width })
            let field = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSTextField }
                .first { $0.stringValue == name })
            return (panel, field)
        }

        let compact = try showName(short)
        let compactWidth = compact.panel.frame.width
        let singleLineHeight = ceil(compact.field.intrinsicContentSize.height)
        XCTAssertEqual(compact.field.frame.height, singleLineHeight)
        XCTAssertGreaterThan(compact.field.frame.width, compact.field.intrinsicContentSize.width)

        let wider = try showName(medium)
        let widerWidth = wider.panel.frame.width
        XCTAssertGreaterThan(widerWidth, compactWidth)
        if let screen = wider.panel.screen, screen.frame.width >= 800 {
            XCTAssertEqual(wider.field.frame.height, singleLineHeight)
            XCTAssertGreaterThan(widerWidth, 580)
        }

        let wrapped = try showName(long)
        XCTAssertGreaterThan(wrapped.field.frame.height, singleLineHeight)
        XCTAssertLessThanOrEqual(wrapped.field.frame.width, 640)
        XCTAssertLessThanOrEqual(wrapped.panel.frame.width,
                                 try XCTUnwrap(wrapped.panel.screen).frame.width - 48)
    }

    private var visible: [NSWindow] { NSApp.windows.filter { $0.title == "操作提示" && $0.isVisible } }

    private func hasLabel(_ title: String, in window: NSWindow) -> Bool {
        window.contentView?.subviews.contains { ($0 as? NSTextField)?.stringValue == title } == true
    }
}
