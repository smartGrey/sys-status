import AVFoundation
import AppKit
import PDFKit
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// A bounded, read-only snapshot. Never use the interactive file validator here:
/// a stale hover must disappear silently rather than raise an operation alert.
struct DesktopPreviewSource: Sendable {
    let file: DesktopFile
    let type: UTType?
    let folder: Bool
    let showHidden: Bool
    let scale: CGFloat

    init?(_ item: DesktopItem, root: URL, identity: DesktopStamp?, showHidden: Bool, scale: CGFloat) {
        let url = URL(fileURLWithPath: item.url.path, isDirectory: item.folder)
        guard let identity, let stamp = item.stamp, item.folder || stamp.regular,
            url.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
            (try? DesktopStamp(root)) == identity,
            let info = try? DesktopStamp.attributes(url), DesktopStamp(info) == stamp,
            info.st_flags & UInt32(SF_DATALESS) == 0,
            let values = try? url.resourceValues(forKeys: [
                .isAliasFileKey, .volumeIsLocalKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
            ]),
            values.volumeIsLocal == true, values.isAliasFile != true,
            values.isUbiquitousItem != true
                || [.current, .downloaded].contains(values.ubiquitousItemDownloadingStatus),
            let file = try? DesktopFile(url, expected: stamp)
        else { return nil }
        self.file = file
        self.type = UTType(filenameExtension: url.pathExtension)
        self.folder = item.folder
        self.showHidden = showHidden
        self.scale = scale
    }

    var key: NSString {
        let r = file.revision
        return "\(file.stamp):\(r.seconds):\(r.nanos):\(r.size):\(scale):\(showHidden):\(file.url.path)" as NSString
    }

    func load() async -> DesktopPreviewContent? {
        guard !Task.isCancelled, (try? file.verify(checkContents: true)) != nil else { return nil }
        let url = file.url
        var content = DesktopPreviewContent()
        if folder {
            content.details = ["文件夹"]
            content.children = children()
        } else {
            let ext = url.pathExtension.lowercased()
            content.details = [
                ext.isEmpty ? "文件" : ext.uppercased(),
                ByteCountFormatter.string(fromByteCount: file.revision.size, countStyle: .file),
            ]
            let limit = Int(344 * scale)
            if type?.conforms(to: .image) == true,
                let source = CGImageSourceCreateWithURL(url as CFURL, nil)
            {
                content.image = Self.thumbnail(source, limit: limit)
                if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                    let w = props[kCGImagePropertyPixelWidth] as? Int,
                    let h = props[kCGImagePropertyPixelHeight] as? Int
                {
                    let rotated = (props[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
                    content.details.insert(rotated ? "\(h) × \(w)" : "\(w) × \(h)", at: 1)
                }
            } else if type == .pdf, let pdf = PDFDocument(url: url), !pdf.isLocked, let page = pdf.page(at: 0) {
                let box = page.bounds(for: .cropBox)
                if !box.isEmpty {
                    let factor = CGFloat(limit) / max(box.width, box.height)
                    let size = CGSize(width: box.width * factor, height: box.height * factor)
                    let rendered = page.thumbnail(of: size, for: .cropBox)
                    content.image = rendered.cgImage(forProposedRect: nil, context: nil, hints: nil)
                }
                content.details.insert("\(pdf.pageCount) 页", at: 1)
            } else if type?.conforms(to: .plainText) == true || type?.conforms(to: .sourceCode) == true
                || type?.conforms(to: .html) == true || type?.conforms(to: .xml) == true
                || [
                    "md", "markdown", "txt", "log", "json", "jsonl", "csv", "yaml", "yml", "toml", "js", "ts", "css",
                    "ini", "sql", "sh",
                ].contains(ext)
            {
                content.text = excerpt()
            } else if type?.conforms(to: .movie) == true || type?.conforms(to: .audio) == true {
                let asset = AVURLAsset(url: url)
                if let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration >= 0,
                    duration < 1e9
                {
                    let n = Int(duration)
                    content.details.insert(String(format: "%02d:%02d", n / 60, n % 60), at: 1)
                }
                guard !Task.isCancelled else { return nil }
                if type?.conforms(to: .movie) == true {
                    content.image = await quickThumbnail()
                } else if let art = try? await asset.load(.commonMetadata).first(where: {
                    $0.commonKey == .commonKeyArtwork
                }),
                    let data = try? await art.load(.dataValue),
                    let source = CGImageSourceCreateWithData(data as CFData, nil)
                {
                    content.image = Self.thumbnail(source, limit: limit)
                }
            } else if [
                "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "rtf", "odt", "ods", "odp",
            ].contains(ext) {
                content.image = await quickThumbnail()
            }
        }
        guard !Task.isCancelled, (try? file.verify(checkContents: true)) != nil else { return nil }
        return content
    }

    private static func thumbnail(_ source: CGImageSource, limit: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: limit,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary)
    }

    func quickThumbnail(size: CGSize = CGSize(width: 324, height: 320)) async -> CGImage? {
        // Quick Look cancels by request identity. Both closures use the same immutable request.
        nonisolated(unsafe) let request = QLThumbnailGenerator.Request(
            fileAt: file.url, size: size,
            scale: scale, representationTypes: .thumbnail)
        return await withTaskCancellationHandler {
            try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
        } onCancel: {
            QLThumbnailGenerator.shared.cancel(request)
        }
    }

    private func children() -> [DesktopPreviewChild]? {
        var options: FileManager.DirectoryEnumerationOptions = [
            .skipsSubdirectoryDescendants, .skipsPackageDescendants,
        ]
        if !showHidden { options.insert(.skipsHiddenFiles) }
        guard
            let enumerator = FileManager.default.enumerator(
                at: file.url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: options)
        else { return nil }
        var names: [DesktopPreviewChild] = []
        while !Task.isCancelled, names.count < 6, let child = enumerator.nextObject() as? URL {
            let flags = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            names.append(
                DesktopPreviewChild(
                    name: child.lastPathComponent,
                    folder: flags?.isDirectory == true && flags?.isSymbolicLink != true))
        }
        return names
    }

    private func excerpt() -> String? {
        let fd = open(file.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, DesktopStamp(info) == file.stamp else { return nil }
        var data = [UInt8](repeating: 0, count: 16384)
        let count = read(fd, &data, data.count)
        guard count > 0 else { return nil }
        let bytes = data.prefix(count)
        let utf16 = bytes.starts(with: [255, 254]) || bytes.starts(with: [254, 255])
        guard utf16 || !bytes.contains(0) else { return nil }
        for trim in 0...(count < file.revision.size ? 3 : 0) {
            if let value = String(bytes: bytes.dropLast(trim), encoding: utf16 ? .utf16 : .utf8) {
                return String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1500))
            }
        }
        return nil
    }
}

struct DesktopPreviewChild: Sendable {
    let name: String
    let folder: Bool
}

struct DesktopPreviewContent: Sendable {
    var details: [String] = []
    var image: CGImage?
    var text: String?
    var children: [DesktopPreviewChild]?
    var cost: Int { (image.map { $0.bytesPerRow * $0.height } ?? 0) + 8192 }
}
