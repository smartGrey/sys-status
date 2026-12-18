import AppKit
import CoreImage
import CryptoKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct DesktopCrop: Codable, Equatable, Sendable {
    var zoom: CGFloat = 1
    var center = CGPoint(x: 0.5, y: 0.5)
    func rect(image: CGSize, target: CGSize) -> CGRect {
        let factor = max(target.width / image.width, target.height / image.height) * max(1, zoom)
        let w = target.width / factor
        let h = target.height / factor
        return CGRect(
            x: max(0, min(image.width - w, center.x * image.width - w / 2)),
            y: max(0, min(image.height - h, center.y * image.height - h / 2)), width: w, height: h)
    }
}

struct DesktopWallpaperStore: Sendable {
    struct Choice: Codable, Sendable {
        let asset: String?
        let output: String
        let crop: DesktopCrop
    }
    struct History: Codable, Sendable {
        var displays: [String: Choice] = [:]
        var recent: [String] = []
        mutating func add(_ choice: Choice, to id: String) {
            displays[id] = choice
            if let key = choice.asset {
                recent = Array(([key] + recent.filter { $0 != key }).prefix(5))
            }
        }
    }
    let directory: URL
    var metadata: URL { directory.appendingPathComponent("history.json") }
    func source(_ key: String) -> URL { directory.appendingPathComponent(key + ".image") }
    func history() throws -> History {
        if !FileManager.default.fileExists(atPath: metadata.path) { return History() }
        return try JSONDecoder().decode(History.self, from: Data(contentsOf: metadata))
    }
    func current(_ id: String) -> URL? {
        guard let choice = try? history().displays[id] else { return nil }
        return directory.appendingPathComponent(choice.output)
    }
    static func image(_ url: URL, limit: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: limit,
            ] as CFDictionary)
    }

    func prepare(_ url: URL?, crop: DesktopCrop, pixels: CGSize) throws -> Choice {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard
            let ctx = CGContext(
                data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw DesktopError("无法生成墙纸") }
        let dest = CGRect(origin: .zero, size: pixels)
        let colors = [
            CGColor(red: 0.29, green: 0.32, blue: 0.36, alpha: 1), CGColor(red: 0.12, green: 0.14, blue: 0.17, alpha: 1),
        ]
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil) {
            ctx.drawLinearGradient(
                gradient, start: CGPoint(x: 0, y: pixels.height), end: CGPoint(x: pixels.width, y: 0), options: [])
        }
        var asset: String?
        if let url {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let target = source(key)
            if !FileManager.default.fileExists(atPath: target.path) { try data.write(to: target, options: .atomic) }
            guard let img = Self.image(target, limit: 10000) else { throw DesktopError("无法读取所选图片") }
            let rect = crop.rect(image: CGSize(width: img.width, height: img.height), target: pixels)
            guard let part = img.cropping(to: rect) else { throw DesktopError("裁剪区域无效") }
            ctx.interpolationQuality = .high
            ctx.draw(part, in: dest)
            asset = key
        }
        let file = UUID().uuidString + ".jpg"
        guard let image = ctx.makeImage(),
            let dst = CGImageDestinationCreateWithURL(
                directory.appendingPathComponent(file) as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw DesktopError("无法保存墙纸") }
        CGImageDestinationAddImage(dst, image, [kCGImageDestinationLossyCompressionQuality: 0.97] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw DesktopError("无法保存墙纸") }
        return Choice(asset: asset, output: file, crop: crop)
    }

    static func render(_ url: URL, size: CGSize, scale: CGFloat) -> CGImage? {
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        guard let raw = image(url, limit: Int(max(pixels.width, pixels.height))) else { return nil }
        let rect = DesktopCrop().rect(image: CGSize(width: raw.width, height: raw.height), target: pixels)
        return raw.cropping(to: rect)
    }

    private static let context = CIContext()

    static func blur(_ original: CGImage, points: CGFloat, width: CGFloat) -> CGImage? {
        guard width > 0 else { return nil }
        guard points > 0 else { return original }
        let pixelsPerPoint = CGFloat(original.width) / width
        let scale = min(1, max(0.25, 1 / (points * pixelsPerPoint)))
        let small = CIImage(cgImage: original).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let glass = small.clampedToExtent().applyingGaussianBlur(sigma: points * pixelsPerPoint * scale)
        return context.createCGImage(glass, from: small.extent)
    }
}

extension DesktopAssistantController {
    func chooseWallpaper() { showPreferences(tab: 2) }

    func applyWallpaper(
        _ source: URL?, crop: DesktopCrop, to screen: NSScreen,
        install: (URL, NSScreen) throws -> Void = { url, target in
            try NSWorkspace.shared.setDesktopImageURL(url, for: target, options: [.allowClipping: true])
        }
    ) async throws {
        let picker = settingsWindow
        let session = wallpaperSession
        let store = wallpapers
        let id = DesktopDisplay.id(screen)
        let size = screen.frame.size
        let scale = screen.backingScaleFactor
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        let choice = try await Task.detached(priority: .userInitiated) { try store.prepare(source, crop: crop, pixels: pixels) }
            .value
        guard settings.enabled, let target = DesktopDisplay.target(settings.display), DesktopDisplay.id(target) == id,
            target.frame.size == size, target.backingScaleFactor == scale, picker === settingsWindow, picker?.isVisible == true,
            preferencesTab == 2, session == wallpaperSession
        else {
            throw DesktopError("目标显示器已变化，请重新打开背景设置")
        }
        let result = store.directory.appendingPathComponent(choice.output)
        var history = try store.history()
        let previous = history
        history.add(choice, to: id)
        try install(result, target)
        try AppDataFile.write(history, to: store.metadata)
        surface?.loadWallpaper()
        let kept = Set(history.recent + history.displays.values.compactMap(\.asset))
        for key in previous.recent where !kept.contains(key) && key.count == 64 && key.allSatisfy(\.isHexDigit) {
            try? FileManager.default.removeItem(at: store.source(key))
        }
        // Let the picker refresh immediately. Only verify the last applied crop.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self, session == wallpaperSession, store.current(id) == result,
                let screen = DesktopDisplay.target(settings.display), DesktopDisplay.id(screen) == id else { return }
            if NSWorkspace.shared.desktopImageURL(for: screen)?.standardizedFileURL != result.standardizedFileURL {
                feedback("请在系统设置中核对墙纸是否已同步")
            }
        }
    }
}

struct DesktopWallpaperPicker: View {
    unowned let owner: DesktopAssistantController
    let screen: NSScreen
    @State private var history = DesktopWallpaperStore.History()
    @State private var source: URL?
    @State private var crop = DesktopCrop()
    @State private var image: CGImage?
    @State private var loading = false
    @State private var applying = false
    @State private var thumbnails: [String: CGImage] = [:]
    private var ratio: CGFloat { screen.frame.width / screen.frame.height }

    private func select(_ url: URL?, saved: DesktopCrop = .init()) {
        source = url
        crop = saved
        image = nil
        loading = url != nil
        guard let url else { return }
        Task {
            let result = await Task.detached { DesktopWallpaperStore.image(url, limit: 2400) }.value
            guard source == url else { return }
            image = result
            loading = false
            if result == nil { owner.feedback("无法读取所选图片") }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(.quaternary)
                WallpaperCropView(image: image, crop: $crop)
                    .aspectRatio(ratio, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 8))
                if loading { ProgressView() }
            }.frame(width: 600, height: 230)
            HStack {
                Text("缩放")
                Slider(value: $crop.zoom, in: 1...4)
                Text("\(Int(crop.zoom*100))%").monospacedDigit().frame(width: 46)
                Button("复位") { crop = .init() }
            }.disabled(image == nil)
            Text("最近使用").font(.headline)
            HStack(spacing: 8) {
                Button {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.image]
                    panel.canChooseDirectories = false
                    if panel.runModal() == .OK, let url = panel.url { select(url) }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "plus")
                        Text("选择图片").font(.caption)
                    }
                    .frame(width: 78, height: 52).overlay(
                        RoundedRectangle(cornerRadius: 8).stroke(.secondary, style: StrokeStyle(lineWidth: 1, dash: [3])))
                }
                Button {
                    select(nil)
                } label: {
                    LinearGradient(
                        colors: [Color(white: 0.33), Color(white: 0.13)], startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                    .frame(width: 78, height: 52).overlay(Text("默认").foregroundStyle(.white)).clipShape(
                        RoundedRectangle(cornerRadius: 8)
                    ).overlay(
                        RoundedRectangle(cornerRadius: 8).stroke(source == nil ? Color.accentColor : .clear, lineWidth: 2))
                }
                ForEach(history.recent, id: \.self) { key in
                    let url = owner.wallpapers.source(key)
                    Button {
                        let saved = history.displays[DesktopDisplay.id(screen)]
                        select(url, saved: saved?.asset == key ? saved!.crop : .init())
                    } label: {
                        ZStack {
                            Color.secondary.opacity(0.15)
                            if let thumbnail = thumbnails[key] {
                                Image(decorative: thumbnail, scale: 1).resizable().scaledToFill()
                            }
                        }.frame(width: 78, height: 52).clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8).stroke(
                                    source == url ? Color.accentColor : .clear, lineWidth: 2))
                    }.task { thumbnails[key] = await Task.detached { DesktopWallpaperStore.image(url, limit: 240) }.value }
                }
            }.buttonStyle(.plain)
            Text("应用后会更换系统墙纸，生效范围由 macOS 的墙纸设置决定。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(applying ? "应用中…" : "应用") {
                    applying = true
                    Task {
                        defer { applying = false }
                        do {
                            try await owner.applyWallpaper(source, crop: crop, to: screen)
                            history = try owner.wallpapers.history()
                            if let key = history.displays[DesktopDisplay.id(screen)]?.asset {
                                source = owner.wallpapers.source(key)
                            }
                        } catch { owner.report(error) }
                    }
                }.disabled(loading || source != nil && image == nil)
            }
        }.disabled(applying).onAppear {
            do { history = try owner.wallpapers.history() } catch { owner.report(error) }
            if let current = history.displays[DesktopDisplay.id(screen)], let asset = current.asset {
                select(owner.wallpapers.source(asset), saved: current.crop)
            }
        }
    }
}

private struct WallpaperCropView: NSViewRepresentable {
    let image: CGImage?
    @Binding var crop: DesktopCrop
    func makeNSView(context: Context) -> Canvas { Canvas() }
    func updateNSView(_ nsView: Canvas, context: Context) {
        nsView.image = image
        nsView.crop = crop
        nsView.update = { crop = $0 }
        nsView.needsDisplay = true
    }
    final class Canvas: NSView {
        var image: CGImage?
        var crop = DesktopCrop()
        var update: ((DesktopCrop) -> Void)?
        var start: (CGPoint, CGRect)?
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            NSGradient(
                starting: NSColor(srgbRed: 0.29, green: 0.32, blue: 0.36, alpha: 1),
                ending: NSColor(srgbRed: 0.12, green: 0.14, blue: 0.17, alpha: 1))?.draw(in: bounds, angle: 65)
            guard let image,
                let piece = image.cropping(
                    to: crop.rect(image: CGSize(width: image.width, height: image.height), target: bounds.size))
            else { return }
            NSImage(cgImage: piece, size: bounds.size).draw(
                in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                update?(.init())
                return
            }
            guard let image else { return }
            start = (
                convert(event.locationInWindow, from: nil),
                crop.rect(image: CGSize(width: image.width, height: image.height), target: bounds.size)
            )
        }
        override func mouseDragged(with event: NSEvent) {
            guard let image, let (a, rect) = start else { return }
            let p = convert(event.locationInWindow, from: nil)
            let imageSize = CGSize(width: image.width, height: image.height)
            crop.center = CGPoint(
                x: (rect.midX - (p.x - a.x) * rect.width / bounds.width) / imageSize.width,
                y: (rect.midY - (p.y - a.y) * rect.height / bounds.height) / imageSize.height)
            let clamped = crop.rect(image: imageSize, target: bounds.size)
            crop.center = CGPoint(x: clamped.midX / imageSize.width, y: clamped.midY / imageSize.height)
            update?(crop)
        }
        override func scrollWheel(with event: NSEvent) {
            if image != nil {
                crop.zoom = min(4, max(1, crop.zoom + event.scrollingDeltaY * 0.012))
                update?(crop)
            }
        }
    }
}
