import AppKit
import SwiftUI
import XCTest

@testable import StatusBarCore

final class DesktopPreviewSizeTests: XCTestCase {
    func testPreferencesUpgradeAndRoundTrip() throws {
        let legacy = Data(#"{"enabled":false,"delay":200,"accelerate":false}"#.utf8)
        var settings = try JSONDecoder().decode(DesktopHoverSettings.self, from: legacy)
        XCTAssertFalse(settings.enabled)
        XCTAssertFalse(settings.accelerate)
        XCTAssertEqual(settings.delay, 200)
        XCTAssertEqual(settings.size, .roomy)
        XCTAssertEqual(DesktopSettings().hover.size, .roomy)
        for preset in DesktopPreviewSize.allCases {
            settings.size = preset
            let data = try JSONEncoder().encode(settings)
            XCTAssertEqual(try JSONDecoder().decode(DesktopHoverSettings.self, from: data), settings)
        }
    }

    func testSideAndWidthAreStableAcrossFileTypes() {
        let screen = CGRect(x: -1651, y: 142, width: 1651, height: 1083)
        for i in 0..<5 {
            let group = CGRect(x: screen.minX + 12 + CGFloat(i) * 327.4, y: 160, width: 317.4, height: 900)
            let layout = DesktopPreviewLayout(preset: .large, group: group, screen: screen, scale: 2)
            XCTAssertEqual(layout.maxWidth, i == 2 ? 646 : 760)
            var right: Bool?
            for width in [layout.maxWidth, 320, 564] {
                let point = CGPoint(x: group.midX, y: group.minY)
                let frame = layout.placement(CGSize(width: width, height: 500), group: group,
                                             pointer: point, anchor: point.y, in: screen)
                XCTAssertTrue(screen.insetBy(dx: 8, dy: 8).contains(frame))
                XCTAssertTrue(frame.minX >= group.maxX + 12 || frame.maxX <= group.minX - 12)
                if let right { XCTAssertEqual(frame.minX > group.maxX, right) }
                right = frame.minX > group.maxX
            }
        }
        let layout = DesktopPreviewLayout(preset: .large, group: screen, screen: screen, scale: 2)
        for x in [screen.midX - 1, screen.midX + 1] {
            let point = CGPoint(x: x, y: screen.midY)
            let frame = layout.placement(CGSize(width: layout.maxWidth, height: 500), group: screen,
                                         pointer: point, anchor: point.y, in: screen)
            XCTAssertFalse(frame.insetBy(dx: -6, dy: -6).contains(point))
        }
    }

    @MainActor
    func testFittedCardsAndGridRespectPresetAndShortScreen() throws {
        let root = try temporaryDirectory()
        for i in 0..<4 { try Data().write(to: root.appending(path: "\(i)" + String(repeating: "预览", count: 30))) }
        let items = try DesktopIndex.read(root, mounts: false, internalDisks: false).entries
        let item = try XCTUnwrap(items.first)
        func image(_ w: Int, _ h: Int) throws -> CGImage {
            let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            return try XCTUnwrap(bitmap?.makeImage())
        }
        let landscape = try image(1600, 900)
        let portrait = try image(900, 1950)
        let tiles = items.map { DesktopPreviewGrid.Tile(item: $0, image: NSImage(size: .zero), thumbnail: true) }
        for height in [1083, 530] {
            let screen = CGRect(x: 0, y: 0, width: 1651, height: height)
            for preset in DesktopPreviewSize.allCases {
                let layout = DesktopPreviewLayout(preset: preset, group: .zero, screen: screen, scale: 2)
                func size(_ content: DesktopPreviewContent) -> CGSize {
                    let card = DesktopHoverCard(item: item, content: content, icon: nil, layout: layout)
                    let size = card.fittedHost(maxHeight: layout.maxHeight).fittingSize
                    XCTAssertLessThanOrEqual(size.height, layout.maxHeight)
                    return size
                }
                let landscapeWidth = size(.init(image: landscape)).width
                XCTAssertEqual(landscapeWidth, min(preset.metrics.imageWidth, ceil(layout.imageBounds.height * 16 / 9) + 20))
                XCTAssertEqual(size(.init(image: portrait)).width, 344)
                XCTAssertEqual(size(.init(text: String(repeating: "行\n", count: 40))).width, preset.metrics.textWidth)
                XCTAssertEqual(size(.init()).width, preset.metrics.infoWidth)
                let grid = DesktopPreviewGrid(tiles: tiles, count: 7, tileSize: layout.tileSize)
                let gridSize = NSHostingView(rootView: grid).fittingSize
                XCTAssertEqual(gridSize.width, preset.metrics.gridWidth)
                XCTAssertLessThanOrEqual(gridSize.height, layout.maxHeight)
            }
        }
    }

    @MainActor
    func testThumbnailResolutionAndCacheKeyFollowTargetAndDisplay() async throws {
        let root = try temporaryDirectory()
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 2000, height: 1250, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(bitmap.makeImage()))
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: root.appending(path: "test.png"))
        let index = try DesktopIndex.read(root, mounts: false, internalDisks: false)
        let item = try XCTUnwrap(index.entries.first)
        let screen = CGRect(x: 0, y: 0, width: 1651, height: 1083)
        var keys = Set<NSString>()
        for scale: CGFloat in [1, 2] {
            let layout = DesktopPreviewLayout(preset: .roomy, group: .zero, screen: screen, scale: scale)
            for size in [layout.tileSize, layout.imageBounds] {
                let source = try XCTUnwrap(DesktopPreviewSource(item, root: root, identity: index.identity,
                    showHidden: false, scale: scale, targetSize: size))
                XCTAssertTrue(keys.insert(source.key).inserted)
                let content = await source.load(childLimit: 0)
                let thumb = try XCTUnwrap(content?.image)
                XCTAssertGreaterThanOrEqual(thumb.width, Int(size.width * scale))
                XCTAssertLessThanOrEqual(thumb.width, Int(max(size.width, size.height) * scale))
            }
        }
    }
}
