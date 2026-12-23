import AppKit
import XCTest
@testable import StatusBarCore

final class StatusPresentationTests: XCTestCase {
    @MainActor
    func testHeaderFillIsOptInAndDraggingRestoresUnderPointer() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let area = screen.visibleFrame
        let original = CGRect(x: area.minX + 32, y: area.minY + 40, width: 520, height: 340)
        let window = StatusPanelWindow(contentRect: original, styleMask: [.borderless, .resizable, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
        window.isMovable = false
        window.beginPinning = { [weak window] in window?.isMovable = true }
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point),
                modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 2, pressure: 1))
        }
        func doubleClick(_ view: PanelDragView) throws {
            let p = NSPoint(x: original.midX, y: original.maxY - 20)
            view.mouseDown(with: try event(.leftMouseDown, at: p))
            view.mouseUp(with: try event(.leftMouseUp, at: p))
        }
        let plain = PanelChrome(title: "普通面板", body: NSView(), window: window)
        plain.layoutSubtreeIfNeeded()
        try doubleClick(try XCTUnwrap(plain.subviews.compactMap { $0 as? TrackedPanelDragView }.first))
        XCTAssertEqual(window.frame, original)
        let body = PanelDragView()
        let chrome = PanelChrome(title: "测试", body: body, window: window, allowsTitlebarFill: true)
        chrome.layoutSubtreeIfNeeded()
        let header = try XCTUnwrap(chrome.subviews.compactMap { $0 as? TrackedPanelDragView }.first)
        try doubleClick(body)
        XCTAssertNil(window.frameBeforeFill)
        try doubleClick(header)
        XCTAssertEqual(window.frame, area)
        XCTAssertFalse(window.isMovable)
        let grab = NSPoint(x: area.minX + area.width * 0.75, y: area.maxY - 19)
        header.mouseDown(with: try event(.leftMouseDown, at: grab))
        header.mouseDragged(with: try event(.leftMouseDragged, at: NSPoint(x: grab.x + 1, y: grab.y - 1)))
        XCTAssertFalse(window.isMovable)
        XCTAssertEqual(window.frame, area)
        let first = NSPoint(x: grab.x - 24, y: grab.y - 30)
        header.mouseDragged(with: try event(.leftMouseDragged, at: first))
        XCTAssertTrue(window.isMovable)
        XCTAssertNil(window.frameBeforeFill)
        XCTAssertEqual(window.frame.size, original.size)
        XCTAssertEqual(window.frame.minX + original.width * 0.75, first.x, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, first.y + 19, accuracy: 1)
        let restored = window.frame
        let second = NSPoint(x: first.x + 12, y: first.y - 16)
        header.mouseDragged(with: try event(.leftMouseDragged, at: second))
        header.mouseUp(with: try event(.leftMouseUp, at: second))
        XCTAssertEqual(window.frame, restored.offsetBy(dx: 12, dy: -16))
        XCTAssertNil(window.frameBeforeFill)
    }

    @MainActor
    func testPromptGlyphUsesOpaqueInkAndTransparentText() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
            let mode = try XCTUnwrap(NSAppearance(named: name))
            let icon = StatusEntry.promptGlyph()
            XCTAssertEqual(icon.size, NSSize(width: 19, height: 18))
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 38, pixelsHigh: 36, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = icon.size
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            mode.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                icon.draw(in: NSRect(origin: .zero, size: icon.size))
                NSGraphicsContext.restoreGraphicsState()
            }
            let ink = try XCTUnwrap(bitmap.colorAt(x: 4, y: 16))
            XCTAssertGreaterThan(ink.alphaComponent, 0.95)
            let dark = mode.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            XCTAssertEqual(ink.redComponent, dark ? 1 : 0, accuracy: 0.15)
            for y in [12, 20] {
                let line = try XCTUnwrap(bitmap.colorAt(x: 23, y: y))
                XCTAssertLessThan(line.alphaComponent, 0.05)
            }
            let leftOfShortLine = try XCTUnwrap(bitmap.colorAt(x: 14, y: 20))
            XCTAssertGreaterThan(leftOfShortLine.alphaComponent, 0.95)
            let rightTail = try XCTUnwrap(bitmap.colorAt(x: 26, y: 31))
            XCTAssertGreaterThan(rightTail.alphaComponent, 0.95)
        }
    }

    @MainActor
    func testFeedbackUsesOneCenteredClickThroughPanel() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let toast = OperationToast()
        defer { toast.hide() }
        let key = NSApp.keyWindow
        toast.show("站点探测已启用", on: screen)
        let panel = try XCTUnwrap(NSApp.windows.first { $0.title == "操作提示" && $0.isVisible })
        toast.show("Google · 新建已切换为快速", on: screen)
        XCTAssertEqual(NSApp.windows.filter { $0.title == "操作提示" && $0.isVisible }.count, 1)
        XCTAssertEqual(panel.frame.midX, screen.frame.midX, accuracy: 1)
        XCTAssertEqual(panel.frame.midY, screen.frame.midY, accuracy: 1)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertTrue(NSApp.keyWindow === key)
        XCTAssertNotNil(view(try XCTUnwrap(panel.contentView)) { (field: NSTextField) in field.stringValue == "Google · 新建已切换为快速" })
        try await waitUntil(timeout: .seconds(3)) { !panel.isVisible }
    }

    @MainActor
    func testReplacingNetworkImageReleasesPreviousFrames() {
        var face = StatusFace()
        weak var first: NSImage?
        for index in 1...240 {
            autoreleasepool {
                _ = face.update(speed: Speed(upload: Double(index), download: 0), connectivity: ConnectivityState())
                if index == 1 { first = face.renderedImage }
            }
        }
        XCTAssertNil(first)
        XCTAssertNotNil(face.renderedImage)
    }

    @MainActor
    func testStatusColorsAcrossAppearances() throws {
        let face = StatusFace()
        XCTAssertEqual(face.width, 34)
        for color in [ArrowColor.normal, .green, .orange, .red] {
            let image = face.image(upload: RateText(999000), download: RateText(1.4e6), color: color)
            try checkColors(image, color: color)
        }
    }

    @MainActor
    private func checkColors(_ image: NSImage, color: ArrowColor) throws {
        for (name, expected) in [(NSAppearance.Name.aqua, 0.0), (.darkAqua, 1.0), (.aqua, 0.0)] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 100, pixelsHigh: 40,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            appearance.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                image.draw(in: NSRect(x: 0, y: 0, width: image.size.width * 2, height: 40))
                NSGraphicsContext.restoreGraphicsState()
                var solidPixels = 0
                var arrowPixels = [0, 0]
                for y in 0..<rep.pixelsHigh {
                    for x in 0..<rep.pixelsWide {
                        guard let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                              pixel.alphaComponent > 0.95 else { continue }
                        solidPixels += 1
                        if x < 8 {
                            arrowPixels[y / 20] += 1
                            switch color {
                            case .normal: break
                            case .green:
                                XCTAssertGreaterThan(pixel.greenComponent, pixel.redComponent)
                                XCTAssertGreaterThan(pixel.greenComponent, pixel.blueComponent)
                                continue
                            case .red:
                                XCTAssertGreaterThan(pixel.redComponent, pixel.greenComponent)
                                XCTAssertGreaterThan(pixel.redComponent, pixel.blueComponent)
                                continue
                            case .orange:
                                XCTAssertGreaterThan(pixel.redComponent, pixel.greenComponent)
                                XCTAssertGreaterThan(pixel.greenComponent, pixel.blueComponent)
                                continue
                            }
                        }
                        for component in [pixel.redComponent, pixel.greenComponent, pixel.blueComponent] {
                            XCTAssertEqual(component, expected, accuracy: 0.04)
                        }
                    }
                }
                XCTAssertGreaterThan(solidPixels, 100)
                for count in arrowPixels { XCTAssertGreaterThan(count, 20) }
            }
        }
    }

    @MainActor
    func testHoverPanelStaysOnTheDisplayWithTheButton() {
        let size = NSSize(width: 148, height: 99)
        for screen in [
            NSRect(x: 65, y: 0, width: 1663, height: 1083),
            NSRect(x: -3200, y: -229, width: 1280, height: 1409),
            NSRect(x: -1920, y: 37, width: 1920, height: 1049)
        ] {
            let button = NSRect(x: screen.maxX - 64, y: screen.maxY + 4, width: 34, height: 22)
            let panel = StatusPanelGeometry.frame(size: size, under: button, within: screen)
            XCTAssertTrue(screen.contains(panel))
            XCTAssertEqual(panel.maxX, screen.maxX)
            XCTAssertEqual(panel.maxY, screen.maxY - 4)
        }
    }

    @MainActor
    func testInactiveMenuBarUsesItsOwnScreenCoordinates() throws {
        let source = NSRect(x: -1920, y: 37, width: 1920, height: 1080)
        let button = NSRect(x: -548, y: 1090.5, width: 34, height: 22)
        let external = NSRect(x: -3200, y: -229, width: 1280, height: 1440)
        let externalButton = try XCTUnwrap(StatusPanelShell.replicaFrame(of: button, from: source, to: external,
                                                                   topRightArea: nil))
        XCTAssertEqual(externalButton, NSRect(x: -2468, y: 1184.5, width: 34, height: 22))

        let builtIn = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        let rightOfNotch = NSRect(x: 956.5, y: 1085, width: 771.5, height: 32)
        let builtInButton = try XCTUnwrap(StatusPanelShell.replicaFrame(of: button, from: source, to: builtIn,
                                                                  topRightArea: rightOfNotch))
        XCTAssertEqual(builtInButton, NSRect(x: 1180, y: 1090.5, width: 34, height: 22))
        XCTAssertNil(StatusPanelShell.replicaFrame(of: button.offsetBy(dx: -250, dy: 0), from: source, to: builtIn,
                                              topRightArea: rightOfNotch))
        XCTAssertNil(StatusPanelShell.replicaFrame(of: button.offsetBy(dx: 0, dy: -60), from: source, to: external,
                                              topRightArea: nil))
    }

    @MainActor
    func testCardTruncationAndAccessibleReadings() throws {
        let row = ConnectivityState.Row(id: "c", name: String(repeating: "长站名", count: 12), enabled: true,
                                        daily: .success(0.132), fresh: .wrongStatus(403),
                                        dailyCount: .init(successes: 7, completed: 7),
                                        freshCount: .init(successes: 2, completed: 2))
        let state = ConnectivityState(rows: [row], rate: "5.2 MB/h")
        let card = HoverCard()
        let size = card.update(state, availableHeight: 200)
        let entry = StatusEntry()
        defer { entry.removeForExit() }
        let button = try XCTUnwrap(entry.item.button)
        let network = NetworkPanel()
        network.setTooltip = { button.toolTip = $0 }
        entry.updateNetwork(speed: nil, connectivity: state)
        network.update(state)
        XCTAssertEqual(button.toolTip, state.hoverTooltip)
        XCTAssertEqual(button.accessibilityHelp(), state.summary)
        XCTAssertTrue(state.summary.contains(row.name + "，复用 132 ms，新建 非预期状态码 403"))
        XCTAssertTrue(state.summary.contains("复用成功率 100%，成功 7 次，完成 7 次，新建成功率 100%，成功 2 次，完成 2 次"))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
        func fields() -> [NSTextField] { descendants(card).compactMap { $0 as? NSTextField } }
        let percentages = fields().filter { $0.stringValue == "100" }.sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertEqual(percentages.count, 2)
        let dailyRate = try XCTUnwrap(percentages.first)
        let freshRate = try XCTUnwrap(percentages.last)
        let slashes = fields().filter { $0.stringValue == "/" }
        XCTAssertEqual(slashes.count, 2)
        let slash = try XCTUnwrap(slashes.last)
        XCTAssertEqual(dailyRate.alignment, .center)
        XCTAssertEqual(freshRate.alignment, .center)
        XCTAssertGreaterThanOrEqual(dailyRate.frame.width, dailyRate.intrinsicContentSize.width)
        let header = try XCTUnwrap(fields().first { $0.stringValue == "成功率(%)" })
        XCTAssertEqual(header.maximumNumberOfLines, 1)
        XCTAssertEqual(header.frame.midX, slash.frame.midX)
        for (title, rate) in [("复用请求", dailyRate), ("新建请求", freshRate)] {
            let subheading = try XCTUnwrap(fields().first { $0.stringValue == title })
            XCTAssertEqual(subheading.frame.midX, rate.frame.midX)
            XCTAssertGreaterThanOrEqual(subheading.frame.width, subheading.intrinsicContentSize.width)
        }
        XCTAssertTrue(fields().contains { $0.stringValue == "网络状况" })
        XCTAssertFalse(fields().contains { $0.stringValue == state.title })
        let waitHeadings = fields().filter { $0.stringValue == "当前等待" }.sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertEqual(waitHeadings.count, 2)
        let countdownHeadings = fields().filter { $0.stringValue == "下次发起" }.sorted { $0.frame.minX < $1.frame.minX }
        let timingViews = descendants(card).compactMap { $0 as? ProbeTimingView }.sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertEqual(countdownHeadings.count, 2)
        XCTAssertEqual(timingViews.count, 2)
        for (heading, timing) in zip(countdownHeadings, timingViews) {
            XCTAssertEqual(heading.frame.midX, timing.frame.minX + ProbeTimingView.nextContentRect.midX)
        }
        for (heading, timing) in zip(waitHeadings, timingViews) {
            XCTAssertEqual(heading.frame.midX, timing.frame.minX + ProbeTimingView.waitTrack.midX)
            XCTAssertGreaterThanOrEqual(heading.frame.width, heading.intrinsicContentSize.width)
        }
        XCTAssertNotNil(view(card) { (button: NSButton) in button.accessibilityLabel() == row.spoken + "，快捷配置" })
        XCTAssertEqual(size.width, 886)

        let many = ConnectivityState(rows: Array(repeating: row, count: 15))
        let compact = card.update(many, availableHeight: 185, availableWidth: 320)
        XCTAssertEqual(compact, NSSize(width: 320, height: 185))
        let scrolls = descendants(card).compactMap { $0 as? NSScrollView }
        XCTAssertTrue(scrolls.contains { $0.hasHorizontalScroller })
        XCTAssertTrue(scrolls.contains { $0.hasVerticalScroller })
        XCTAssertEqual(fields().filter { $0.stringValue == row.name }.count, 15)
        XCTAssertEqual(fields().filter { $0.stringValue == "/" }.map(\.frame.minX), Array(repeating: slash.frame.minX, count: 16))
        XCTAssertEqual(size.width, card.update(many, availableHeight: 185).width)
    }

    @MainActor
    func testHiddenMenuBarRequiresFreshDwellAfterReveal() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let rect = CGRect(x: 10, y: 12, width: 48, height: 24)
        let point = CGPoint(x: 22, y: 16)
        var sample = StatusHover.Sample.revealing
        var shown: [StatusModule] = []
        let monitor = StatusHover(resolve: { _ in sample }, present: { shown.append($0.module) })
        defer { monitor.cancel() }
        func check(_ time: Double, moved: Bool = false) { monitor.sample(at: point, moved: moved, now: time) }
        check(0, moved: true)
        check(0.3)
        sample = .visible(.init(module: .network, anchor: rect, screen: screen))
        check(0.4)
        check(0.55)
        XCTAssertTrue(shown.isEmpty)
        sample = .revealing
        check(0.57)
        sample = .visible(.init(module: .network, anchor: rect, screen: screen))
        check(0.8)
        check(0.91)
        XCTAssertTrue(shown.isEmpty)
        check(0.97)
        XCTAssertEqual(shown, [.network])

        check(1, moved: true)
        sample = .visible(.init(module: .system, anchor: rect, screen: screen))
        check(1.17)
        XCTAssertEqual(shown, [.network])
        check(1.35)
        XCTAssertEqual(shown, [.network, .system])
        sample = .revealing
        check(2, moved: true)
        check(3.3)
        sample = .visible(.init(module: .network, anchor: rect, screen: screen))
        check(3.4)
        check(3.7)
        XCTAssertEqual(shown, [.network, .system])
    }

    @MainActor
    func testHoverUsesStatusButtonProxyOnVisibleReplica() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let entry = StatusEntry()
        defer { entry.removeForExit() }
        entry.updatePrompts(true)
        let proxy = Int(UInt32.max) + 1
        let source = screen.frame.offsetBy(dx: -screen.frame.width, dy: 96)
        let button = CGRect(x: source.maxX - 240, y: source.maxY - 26, width: entry.item.length, height: 22)
        let replica = button.offsetBy(dx: screen.frame.width, dy: -96)
        let bar: [String: Any] = [
            kCGWindowBounds as String: CGRect(x: screen.frame.minX, y: 0, width: screen.frame.width, height: 30).dictionaryRepresentation,
            kCGWindowIsOnscreen as String: true, kCGWindowAlpha as String: 1.0,
            kCGWindowLayer as String: Int(CGWindowLevelForKey(.mainMenuWindow))
        ]
        let network = try XCTUnwrap(entry.region(.network, of: replica))
        let prompts = try XCTUnwrap(entry.region(.prompts, of: replica))
        var front = 0
        var shown: [StatusHover.Hit] = []
        let hover = StatusHover(resolve: { point in
            entry.hoverSample(at: point, on: screen, button: (button, source, proxy)) { point, target, number in
                let hit = StatusHover.frontWindow(statusButtonWindowNumber: number) { $0 == proxy ? 37 : front }
                return hit == 37 && StatusHover.matchesMenuBar(bar, at: point, screen: target.frame,
                                                               primaryTop: screen.frame.maxY)
            }
        }, present: { shown.append($0) })
        defer { hover.cancel() }
        let a = CGPoint(x: network.midX, y: network.midY)
        let b = CGPoint(x: prompts.midX, y: prompts.midY)
        hover.sample(at: a, moved: true, now: 0)
        hover.sample(at: b, moved: true, now: 0.12)
        hover.sample(at: b, moved: false, now: 0.27)
        XCTAssertTrue(shown.isEmpty)
        hover.sample(at: b, moved: false, now: 0.29)
        XCTAssertEqual(shown, [.init(module: .prompts, anchor: prompts, screen: screen)])

        front = 42 // A covering app must not be skipped to reach the bar.
        hover.sample(at: a, moved: true, now: 1)
        hover.sample(at: a, moved: false, now: 1.2)
        XCTAssertEqual(shown.count, 1)
    }

    @MainActor
    func testHoverResolvesOnlyOwnButtonProxyAndIncludesDisplayTop() {
        let display = CGRect(x: -100, y: 200, width: 400, height: 600)
        let top = CGPoint(x: 0, y: 800)
        XCTAssertTrue(StatusHover.contains(top, on: display))
        XCTAssertFalse(StatusHover.contains(top, on: display.offsetBy(dx: 0, dy: 600)))
        XCTAssertFalse(StatusHover.contains(.init(x: 300, y: 790), on: display))
        let proxy = Int(UInt32.max) + 1
        func resolve(_ number: Int, front: Int = 0) -> Int {
            StatusHover.frontWindow(statusButtonWindowNumber: number) { $0 == 0 ? front : 37 }
        }
        XCTAssertEqual(resolve(proxy), 37)
        XCTAssertEqual(resolve(proxy, front: 23), 23)
        XCTAssertEqual(resolve(proxy, front: -1), -1)
        XCTAssertEqual(resolve(0), 0)
        XCTAssertEqual(resolve(-1), 0)
        XCTAssertEqual(resolve(21), 0)
        XCTAssertEqual(StatusHover.frontWindow(statusButtonWindowNumber: proxy) { _ in 0 }, 0)
    }

    @MainActor
    func testMenuBarHitOnOffsetDisplayRejectsSlidingAndWrongScreenWindows() {
        let external = CGRect(x: -1920, y: 300, width: 1920, height: 1080)
        let bar = CGRect(x: -1920, y: -300, width: 1920, height: 24)
        func matches(_ bounds: CGRect, _ y: CGFloat = 1370, layer: CGWindowLevelKey = .mainMenuWindow,
                     onScreen: Bool = true, alpha: Double = 1) -> Bool {
            let info: [String: Any] = [
                kCGWindowBounds as String: bounds.dictionaryRepresentation,
                kCGWindowLayer as String: Int(CGWindowLevelForKey(layer)),
                kCGWindowAlpha as String: alpha, kCGWindowIsOnscreen as String: onScreen
            ]
            return StatusHover.matchesMenuBar(info, at: .init(x: -220, y: y), screen: external, primaryTop: 1080)
        }
        XCTAssertTrue(matches(bar))
        XCTAssertTrue(matches(bar, external.maxY))
        XCTAssertFalse(matches(bar, layer: .normalWindow))
        XCTAssertFalse(matches(bar, onScreen: false))
        XCTAssertFalse(matches(bar, alpha: 0))
        XCTAssertFalse(matches(bar.offsetBy(dx: 0, dy: -8)))
        XCTAssertFalse(matches(bar.offsetBy(dx: 1920, dy: 300)))
        XCTAssertFalse(matches(bar, 1330))
        XCTAssertFalse(matches(bar.insetBy(dx: 30, dy: 0)))
    }

    @MainActor
    func testMenuBarAgentNeedsVisibleSystemBarBelowIt() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 24)
        let bar: [String: Any] = [
            kCGWindowLayer as String: Int(CGWindowLevelForKey(.mainMenuWindow)),
            kCGWindowBounds as String: bounds.dictionaryRepresentation,
            kCGWindowIsOnscreen as String: true, kCGWindowAlpha as String: 1.0
        ]
        var front = bar
        front[kCGWindowLayer as String] = Int(CGWindowLevelForKey(.statusWindow))
        front[kCGWindowOwnerPID as String] = pid_t(12)
        func matches(_ underlying: [String: Any]?, owner: String = "com.apple.MenuBarAgent") -> Bool {
            StatusHover.matchesMenuBar(front, at: .init(x: 1700, y: 1070), screen: screen, primaryTop: 1080,
                                       owner: { _ in owner }, below: { underlying })
        }
        XCTAssertTrue(matches(bar))
        XCTAssertFalse(matches(bar, owner: "test.overlay"))
        XCTAssertFalse(matches(nil))
        XCTAssertFalse(matches(front))
        var hidden = bar
        hidden[kCGWindowIsOnscreen as String] = false
        XCTAssertFalse(matches(hidden))
    }

    @MainActor
    func testHoverDwellRequiresPointerToRemainOverNetwork() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let entry = StatusEntry()
        let network = NetworkPanel()
        let hover = StatusPanelShell(item: entry.item, content: network.panelContent)
        defer { hover.stop(); entry.removeForExit() }
        let anchor = NSRect(x: screen.frame.midX, y: screen.visibleFrame.maxY, width: 40, height: 24)
        let inside = NSPoint(x: anchor.midX, y: anchor.midY)
        var pointer = inside
        let monitor = StatusHover(pointerLocation: { pointer }, resolve: { p in
            anchor.contains(p) ? .visible(.init(module: .network, anchor: anchor, screen: screen)) : .outside
        }, present: { hover.presentPreview($0) })
        defer { monitor.cancel() }
        func schedule() { monitor.sample(at: pointer, moved: true) }
        func visiblePanel() -> NSWindow? { NSApp.windows.first { $0.title == "网络状况" && $0.isVisible } }

        schedule()
        XCTAssertNil(visiblePanel())
        pointer.x = anchor.maxX + 10
        try await Task.sleep(for: .milliseconds(240))
        XCTAssertNil(visiblePanel())

        pointer = inside
        schedule()
        hover.setMenuOpen(true)
        monitor.cancel()
        hover.setMenuOpen(false)
        try await Task.sleep(for: .milliseconds(240))
        XCTAssertNil(visiblePanel())

        schedule()
        try await waitUntil { visiblePanel()?.alphaValue == 1 }
    }

    @MainActor
    func testSiteFilterKeepsQuickConfigurationAnchoredUntilDismissed() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let anchor = NSRect(x: screen.frame.midX, y: screen.visibleFrame.maxY, width: 30, height: 22)
        let outside = NSPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.minY + 1)
        func pointerEvent(at time: TimeInterval) -> NSEvent {
            NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: time,
                               windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        for (clickOpened, pinned) in [(false, false), (true, false), (true, true)] {
            let entry = StatusEntry()
            var duringMenu: ((NSView) -> Void)?
            let panel = NetworkPanel(popUpSiteMenu: { _, view in duringMenu?(view) })
            let shell = StatusPanelShell(item: entry.item, content: panel.panelContent)
            panel.keepOpen = { shell.keepPreviewOpen() }
            defer { shell.stop(); entry.removeForExit() }
            var site = ConnectivityState.Row(id: "id", name: "测试服务", enabled: true)
            panel.update(.init(rows: [site]))
            shell.start()
            if clickOpened { shell.click(under: anchor, on: screen) }
            else { shell.show(under: anchor, on: screen) }
            let window = try XCTUnwrap(NSApp.windows.first { $0.title == "网络状况" && $0.isVisible } as? StatusPanelWindow)
            if pinned { window.togglePinned?() }
            let card = try XCTUnwrap(window.contentView)
            func siteButton() -> NSButton? { view(card) { (b: NSButton) in b.toolTip == "测试服务 · 快捷配置" } }
            let button = try XCTUnwrap(siteButton())
            XCTAssertFalse(window.frame.contains(outside))
            panel.withSiteMenu = { id, present in
                XCTAssertEqual(id, site.id)
                present(NSMenu())
            }
            var menuClick: NSEvent?
            duringMenu = { view in
                XCTAssertTrue(view === button)
                XCTAssertEqual(shell.opened, !pinned)
                XCTAssertEqual(shell.isPinned, pinned)
                XCTAssertTrue(window.protectsInteraction())
                let event = pointerEvent(at: ProcessInfo.processInfo.systemUptime)
                XCTAssertTrue(panel.ownsSiteMenuEvent(event))
                menuClick = event
                site = .init(id: site.id, name: site.name, enabled: false)
                panel.update(.init(rows: [site]))
                XCTAssertTrue(siteButton() === button)
            }
            button.performClick(nil)
            duringMenu = nil
            XCTAssertTrue(panel.ownsSiteMenuEvent(try XCTUnwrap(menuClick)))
            XCTAssertTrue(window.isVisible)
            XCTAssertNil(siteButton())
            XCTAssertFalse(window.protectsInteraction())

            let filter = try XCTUnwrap(view(card) { (b: NSButton) in b.title == "显示所有站点" })
            panel.setShowAllSites = { $0 }
            filter.performClick(nil)
            XCTAssertNotNil(siteButton())

            let laterClick = pointerEvent(at: ProcessInfo.processInfo.systemUptime + 1)
            XCTAssertFalse(panel.ownsSiteMenuEvent(laterClick))
            shell.handle(laterClick, at: outside)
            XCTAssertEqual(window.isVisible, pinned)
        }
    }

    @MainActor
    func testPinnedHoverKeepsItsPositionAndAllowsBackgroundDrag() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let bounds = screen.visibleFrame
        let anchor = NSRect(x: bounds.midX, y: bounds.maxY, width: 40, height: 24)
        let entry = StatusEntry()
        let network = NetworkPanel()
        let hover = StatusPanelShell(item: entry.item, content: network.panelContent)
        defer { hover.stop(); entry.removeForExit() }
        hover.resetPosition()
        let row = ConnectivityState.Row(id: "site", name: "测试服务", enabled: true)
        network.update(.init(rows: [row]))
        let key = NSApp.keyWindow
        hover.show(under: anchor, on: screen)
        let panel = try XCTUnwrap(NSApp.windows.first { $0.title == "网络状况" && $0.isVisible })
        let card = try XCTUnwrap(panel.contentView as? HoverCard)
        let pin = try XCTUnwrap(view(card) { (button: NSButton) in button.toolTip == "固定在最前" })
        let probe = try XCTUnwrap(view(card) { (button: NSButton) in button.title == "立即探测" })
        XCTAssertFalse(panel.isMovable)
        XCTAssertTrue(pin.acceptsFirstMouse(for: nil))
        XCTAssertFalse(pin.isBordered)
        let center = NSPoint(x: card.bounds.midX, y: card.bounds.midY)
        XCTAssertTrue(card.canDrag(at: center))
        pin.performClick(nil)
        XCTAssertEqual(pin.state, .on)
        XCTAssertTrue(pin.isBordered)
        XCTAssertTrue(panel.isMovable)
        XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.normal.rawValue)
        XCTAssertTrue(NSApp.keyWindow === key)
        func hit(at point: NSPoint) -> NSView? {
            card.hitTest(card.superview?.convert(point, from: nil) ?? point)
        }
        let dragTarget = try XCTUnwrap(hit(at: center))
        XCTAssertTrue(dragTarget.acceptsFirstMouse(for: nil))
        // Check AppKit's actual target across the full card, including inside the scrolling table.
        let site = try XCTUnwrap(view(card) { (button: NSButton) in button.accessibilityLabel()?.contains("快捷配置") == true })
        let config = try XCTUnwrap(view(card) { (button: NSButton) in button.title == "探测配置" })
        let all = try XCTUnwrap(view(card) { (button: NSButton) in button.title == "显示所有站点" })
        let speedTest = try XCTUnwrap(view(card) { (button: NSButton) in button.title == "公网测速" })
        let display = try XCTUnwrap(view(card) { (button: NSButton) in button.title == "显示设置" })
        let controls = [pin, probe, site, config, all, speedTest, display]
        for x in stride(from: 3.0, to: card.bounds.width, by: 13) {
            for y in stride(from: 3.0, to: card.bounds.height, by: 13) {
                let point = NSPoint(x: x, y: y)
                if controls.contains(where: { $0.bounds.contains($0.convert(point, from: nil)) }) { continue }
                XCTAssertTrue(card.canDrag(at: point))
                XCTAssertTrue(hit(at: point) === dragTarget, "Different drag target at \(point)")
            }
        }
        for title in ["网络状况", "下次发起", "站点", "预计探测流量 0 B/h"] {
            let label = try XCTUnwrap(view(card) { (field: NSTextField) in field.stringValue == title })
            let point = label.convert(NSPoint(x: label.bounds.midX, y: label.bounds.midY), to: nil)
            XCTAssertTrue(hit(at: point) === dragTarget, title)
        }
        for button in controls {
            let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            XCTAssertTrue(hit(at: center) === button, button.title)
            XCTAssertFalse(card.canDrag(at: button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)))
        }

        panel.setFrameOrigin(NSPoint(x: bounds.minX + 30, y: bounds.minY + 80))
        let moved = panel.frame
        hover.trackAnchor { _ in XCTFail("A pinned panel must not follow the menu bar"); return anchor }
        hover.setMenuOpen(true)
        network.update(.init(rows: [row], rate: "10 KB/h"))
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame, moved)
        network.update(.init(rows: [row, row]))
        XCTAssertEqual(panel.frame.minX, moved.minX)
        XCTAssertEqual(panel.frame.maxY, moved.maxY)
        pin.performClick(nil)
        XCTAssertEqual(pin.state, .off)
        XCTAssertFalse(pin.isBordered)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(panel.isMovable)
    }

    @MainActor
    func testProbeWaitStaysHiddenForFirst250Milliseconds() throws {
        let timing = ProbeTimingView()
        func configure(starts: [TimeInterval]) {
            timing.configure(ProbeLaneTimeline(result: .success(0.08), next: 30, settings: ProbeLane.fresh.defaults,
                                               full: false, starts: starts), name: "站点 · 新建", enabled: true)
        }

        configure(starts: [10, 10.125])
        XCTAssertNil(timing.liveWaitDetail(at: 10.249))
        let first = try XCTUnwrap(timing.liveWaitDetail(at: 10.25))
        XCTAssertTrue(first.contains("请求 1"))
        XCTAssertFalse(first.contains("请求 2"))
        XCTAssertTrue(try XCTUnwrap(timing.liveWaitDetail(at: 10.375)).contains("请求 2"))
        configure(starts: [10.125])
        XCTAssertFalse(try XCTUnwrap(timing.liveWaitDetail(at: 10.375)).contains("请求 2"))
        configure(starts: [])
        XCTAssertNil(timing.liveWaitDetail(at: 10.4))
        XCTAssertTrue((timing.accessibilityValue() as? String)?.hasPrefix("80 ms") == true)
    }

    @MainActor
    func testHoverBridgeAndButtonOnFirstClick() throws {
        let anchor = NSRect(x: -180, y: 800, width: 40, height: 24)
        let panel = NSRect(x: -790, y: 580, width: 780, height: 216)
        XCTAssertTrue(StatusPanelShell.retainsHover(at: .init(x: -170, y: 798), anchor: anchor, panel: panel))
        XCTAssertTrue(StatusPanelShell.retainsHover(at: .init(x: -20, y: 588), anchor: anchor, panel: panel))
        XCTAssertFalse(StatusPanelShell.retainsHover(at: .init(x: -30, y: 798), anchor: anchor, panel: panel))
        let now = ProcessInfo.processInfo.systemUptime
        let card = HoverCard()
        let sites = [ConnectivityState.Row(id: "g", name: "Google", enabled: true,
                                           dailyCount: .init(successes: 20, completed: 20),
                                           freshCount: .init(successes: 8, completed: 10)),
                     .init(id: "c", name: "Cursor", enabled: true, freshCount: .init(successes: 0, completed: 2)),
                     .init(id: "n", name: "NAS", enabled: true, isTCP: true)]
        let size = card.update(.init(rows: sites), availableHeight: 400)
        let fast = ProbeLaneTimeline(result: .success(0.8), next: now + 3, settings: ProbeLane.fresh.defaults, full: true, starts: [now - 7, now - 1])
        let slow = ProbeLaneTimeline(result: .success(0.801), next: now + 12, settings: ProbeLane.daily.defaults, full: false, starts: [])
        let failed = ProbeLaneTimeline(result: .connectionRefused, next: now + 123, settings: ProbeLane.fresh.defaults, full: false, starts: [])
        card.setTimeline(.init(lanes: ["g": [.fresh: fast, .daily: slow], "c": [.fresh: slow], "n": [.fresh: failed]]))
        for value in ["0", "80", "801 ms", "连接被拒绝"] {
            let field = try XCTUnwrap(view(card) { (field: NSTextField) in field.stringValue == value })
            XCTAssertEqual(field.textColor, HoverPalette.warning, value)
        }
        for (value, color) in [("800 ms", NSColor.labelColor), ("100", .secondaryLabelColor)] {
            let field = try XCTUnwrap(view(card) { (field: NSTextField) in field.stringValue == value })
            XCTAssertEqual(field.textColor, color, value)
        }
        XCTAssertNotNil(view(card) { (field: NSTextField) in field.stringValue == "—" && field.textColor == .secondaryLabelColor })
        XCTAssertNil(view(card) { (field: NSTextField) in field.stringValue == "—" && field.textColor == HoverPalette.warning })
        let display = NetworkDisplaySettings(slowMilliseconds: 801, minimumSuccessPercent: 80, waitMilliseconds: 0,
                                             slowColor: .blue, successColor: .teal)
        card.setDisplaySettings(display)
        let expected: [(String, NSColor)] = [("80", .secondaryLabelColor), ("0", display.successColor.color),
                                             ("801 ms", .labelColor), ("连接被拒绝", HoverPalette.warning)]
        for (value, color) in expected {
            let field = try XCTUnwrap(view(card) { (field: NSTextField) in field.stringValue == value })
            XCTAssertEqual(field.textColor?.usingColorSpace(.sRGB), color.usingColorSpace(.sRGB), value)
        }
        let timing = try XCTUnwrap(view(card) { (cell: ProbeTimingView) in cell.accessibilityLabel() == "Google · 新建" })
        XCTAssertNil(timing.liveWaitDetail(at: now - 7.001))
        XCTAssertNotNil(timing.liveWaitDetail(at: now - 7))
        var revised = display
        revised.slowMilliseconds = 799
        revised.waitMilliseconds = 500
        card.setDisplaySettings(revised)
        let slowLabel = try XCTUnwrap(view(timing) { (field: NSTextField) in field.stringValue == "800 ms" })
        XCTAssertEqual(slowLabel.textColor?.usingColorSpace(.sRGB), revised.slowColor.color.usingColorSpace(.sRGB))
        XCTAssertFalse(try XCTUnwrap(timing.liveWaitDetail(at: now - 0.501)).contains("请求 2"))
        XCTAssertTrue(try XCTUnwrap(timing.liveWaitDetail(at: now - 0.5)).contains("请求 2"))
        card.setDisplaySettings(.init())

        XCTAssertNil(card.clock)
        card.setVisible(true)
        let clock = try XCTUnwrap(card.clock)
        let button = try XCTUnwrap(card.contentView?.subviews.compactMap { $0 as? NSButton }.first { $0.title == "立即探测" })
        var clicks = 0
        card.probeNow = { clicks += 1 }
        XCTAssertTrue(button.acceptsFirstMouse(for: nil))
        XCTAssertTrue(button.isEnabled)
        button.performClick(nil)
        XCTAssertEqual(clicks, 1)
        let window = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = card
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            card.setPinned(appearance == .darkAqua)
            window.appearance = NSAppearance(named: appearance)
            window.display()
            let bitmap = try XCTUnwrap(card.bitmapImageRepForCachingDisplay(in: card.bounds))
            card.cacheDisplay(in: card.bounds, to: bitmap)
            let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
            attachment.name = "probe-hover-" + appearance.rawValue
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        card.setVisible(false)
        XCTAssertFalse(clock.isValid)
        XCTAssertNil(card.clock)
        card.setTimeline(.init())
        XCTAssertFalse(button.isEnabled)
    }
}
