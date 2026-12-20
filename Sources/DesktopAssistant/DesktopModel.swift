import Darwin
import Foundation

struct DesktopError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Names and paths can be reused. Stat the directory entry itself, never a symlink's target.
struct DesktopStamp: Codable, Hashable, Sendable {
    let device: Int32
    let inode: UInt64
    let birth: Int
    let nanos: Int
    let mode: UInt16
    let multipleLinks: Bool
    var folder: Bool { mode == S_IFDIR }
    var regular: Bool { mode == S_IFREG }

    static func attributes(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info
    }

    init(_ url: URL) throws { self.init(try Self.attributes(url)) }

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        birth = info.st_birthtimespec.tv_sec
        nanos = info.st_birthtimespec.tv_nsec
        mode = info.st_mode & S_IFMT
        multipleLinks = mode != S_IFDIR && info.st_nlink > 1
    }

    func key(volume: String, name: String) -> String {
        "\(volume):\(inode):\(birth):\(nanos)" + (multipleLinks ? ":" + name : "")
    }
}

struct DesktopItem: Identifiable, Sendable, Equatable {
    let id: String
    let url: URL
    let stamp: DesktopStamp?
    let folder: Bool
    let hidden: Bool
    let added: Date
    let modified: Date
    var volume: Bool { stamp == nil }
    var thumbnailKey: String { id + "|" + name + "|" + String(modified.timeIntervalSince1970) }
    var name: String {
        volume && url.path == "/" ? FileManager.default.displayName(atPath: url.path) : url.lastPathComponent
    }
}

struct DesktopIndex: Sendable {
    let root: URL
    let identity: DesktopStamp
    let entries: [DesktopItem]
    let volumes: [DesktopItem]

    static func isFinderRecord(_ name: String) -> Bool {
        name.caseInsensitiveCompare(".DS_Store") == .orderedSame
    }

    static func read(_ root: URL, mounts: Bool, internalDisks: Bool) throws -> DesktopIndex {
        let fm = FileManager.default
        let identity = try DesktopStamp(root)
        guard identity.folder else { throw DesktopError("桌面目录不可用") }
        let volume = try root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString ?? String(identity.device)
        let keys: Set<URLResourceKey> = [.isPackageKey, .isHiddenKey, .addedToDirectoryDateKey, .contentModificationDateKey]
        let urls = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
        var entries: [DesktopItem] = []
        for url in urls where !isFinderRecord(url.lastPathComponent) {
            do {
                let stamp = try DesktopStamp(url)
                let info = try? url.resourceValues(forKeys: keys)
                let name = url.lastPathComponent
                let key = stamp.key(volume: volume, name: name)
                entries.append(
                    .init(
                        id: key, url: url, stamp: stamp,
                        folder: stamp.folder && info?.isPackage == false,
                        hidden: name.hasPrefix(".") || info?.isHidden == true,
                        added: info?.addedToDirectoryDate ?? .distantPast,
                        modified: info?.contentModificationDate ?? .distantPast))
            } catch let e as POSIXError where e.code == .ENOENT { continue }
        }
        guard try DesktopStamp(root) == identity, Set(entries.map(\.id)).count == entries.count else {
            throw DesktopError("桌面正在变化，请重新读取")
        }
        entries.sort {
            $0.added == $1.added ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.added > $1.added
        }
        var volumes: [DesktopItem] = []
        if mounts {
            let keys: Set<URLResourceKey> = [.volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsRemovableKey]
            for url in fm.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? [] {
                let info = try? url.resourceValues(forKeys: keys)
                if !internalDisks
                    && (url.path == "/"
                        || (info?.volumeIsInternal == true && info?.volumeIsEjectable != true
                            && info?.volumeIsRemovable != true))
                {
                    continue
                }
                volumes.append(
                    .init(
                        id: "mount:" + url.path, url: url, stamp: nil, folder: false,
                        hidden: false, added: .distantPast, modified: .distantPast))
            }
        }
        return .init(root: root, identity: identity, entries: entries, volumes: volumes)
    }
}

struct DesktopPart: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var title = ""
    var folded = false
    var items: [String] = []
}

struct DesktopGroup: Codable, Equatable, Identifiable {
    static let inbox = "default", disks = "volumes", recent = "recent", search = "search"
    var id = UUID().uuidString
    var name: String
    var collapsed = false
    var directoriesFirst = false
    // The first part has no separator. All subsequent parts own their leading divider.
    var parts = [DesktopPart()]
    var items: [String] { parts.flatMap(\.items) }
    var ordinary: Bool { ![Self.disks, Self.search, Self.recent].contains(id) }
    var permanent: Bool { !ordinary || id == Self.inbox }

    mutating func split(before item: String, visualOrder: [String]) {
        guard ordinary, let p = parts.firstIndex(where: { $0.items.contains(item) }) else { return }
        let members = Set(parts[p].items)
        let ordered = visualOrder.filter(members.contains)
        guard let i = ordered.firstIndex(of: item), i > 0 else { return }
        let moved = Set(ordered[i...])
        let tail = parts[p].items.filter(moved.contains)
        parts[p].items.removeAll(where: moved.contains)
        parts.insert(DesktopPart(items: tail), at: p + 1)
    }
    mutating func merge(_ id: String) {
        guard let i = parts.firstIndex(where: { $0.id == id }), i > 0 else { return }
        let part = parts.remove(at: i)
        parts[i - 1].items += part.items
        parts[i - 1].folded = false
    }
    mutating func prune() {
        if parts.count > 1 {
            for i in parts.indices.dropFirst().reversed() where parts[i].items.isEmpty && parts[i].title.isEmpty {
                parts.remove(at: i)
            }
            if parts[0].items.isEmpty && parts.count > 1 && parts[1].title.isEmpty {
                parts.removeFirst()
                parts[0].folded = false
            }
        }
    }
}

struct DesktopTag: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var name: String
    var color: Int
}

struct DesktopOrganization: Codable, Equatable {
    var groups = [
        DesktopGroup(id: DesktopGroup.inbox, name: "默认分组"),
        DesktopGroup(id: DesktopGroup.disks, name: "挂载盘"),
        DesktopGroup(id: DesktopGroup.search, name: "搜索"),
        DesktopGroup(id: DesktopGroup.recent, name: "最近文件"),
    ]
    var columns = [[DesktopGroup.inbox], [], [], [], [DesktopGroup.search, DesktopGroup.recent, DesktopGroup.disks]]
    var weights = Array(repeating: CGFloat(1), count: 5)
    var bottom = Set<String>()
    var tags: [DesktopTag] = []
    var labels: [String: [String]] = [:]

    func group(_ id: String) -> DesktopGroup? { groups.first { $0.id == id } }
    mutating func edit(_ id: String, _ change: (inout DesktopGroup) -> Void) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        change(&groups[index])
    }
    mutating func resize(_ count: Int) {
        guard (2...8).contains(count) else { return }
        if columns.count > count {
            let tail = columns[count...].flatMap { $0 }
            columns.removeLast(columns.count - count)
            columns[count - 1].append(contentsOf: tail)
        }
        while columns.count < count { columns.insert([], at: max(0, columns.count - 1)) }
        weights = Array(repeating: 1, count: count)
        normalizeColumns()
    }
    mutating func normalizeColumns() {
        for i in columns.indices {
            let ids = columns[i]
            columns[i] = ids.filter { !bottom.contains($0) } + ids.filter(bottom.contains)
        }
    }
    mutating func place(_ id: String, in column: Int, before anchor: String?, atBottom: Bool = false) {
        guard group(id) != nil, columns.indices.contains(column), anchor != id else { return }
        for i in columns.indices { columns[i].removeAll { $0 == id } }
        let i = anchor.flatMap { columns[column].firstIndex(of: $0) } ?? columns[column].count
        columns[column].insert(id, at: i)
        if atBottom { bottom.insert(id) } else { bottom.remove(id) }
        normalizeColumns()
    }

    mutating func reconcile(_ ids: [String]) {
        let live = Set(ids)
        var seen = Set<String>()
        for i in groups.indices {
            for p in groups[i].parts.indices {
                groups[i].parts[p].items = groups[i].parts[p].items.filter { live.contains($0) && seen.insert($0).inserted }
            }
            groups[i].prune()
        }
        let added = ids.filter { !seen.contains($0) }
        edit(DesktopGroup.inbox) { $0.parts[$0.parts.count - 1].items += added }
        labels = labels.filter { live.contains($0.key) && !$0.value.isEmpty }
    }

    mutating func put(
        _ ids: [String], in target: String, before: String? = nil, part: String? = nil, folders: Set<String> = []
    ) {
        guard let group = group(target), group.ordinary, !ids.isEmpty, Set(ids).count == ids.count else { return }
        let moving = Set(ids)
        let dest =
            group.parts.firstIndex { $0.id == part } ?? group.parts.firstIndex { $0.items.contains(before ?? "") } ?? group
            .parts.count - 1
        let anchor = before.flatMap { item in
            group.parts[dest].items.drop(while: { $0 != item }).first(where: { !moving.contains($0) })
        }
        for i in groups.indices {
            for j in groups[i].parts.indices { groups[i].parts[j].items.removeAll(where: moving.contains) }
            if groups[i].id == target {
                let items = groups[i].parts[dest].items
                if group.directoriesFirst, !moving.isDisjoint(with: folders), !moving.isSubset(of: folders) {
                    // The visual boundary can span two unrelated positions in the manual order.
                    // Keep that order intact when the user later turns off directories first.
                    let firstFile = items.firstIndex { !folders.contains($0) } ?? items.count
                    var placed = items
                    placed.append(contentsOf: ids.filter(folders.contains))
                    placed.insert(contentsOf: ids.filter { !folders.contains($0) }, at: firstFile)
                    groups[i].parts[dest].items = placed
                } else {
                    let position = anchor.flatMap { items.firstIndex(of: $0) } ?? items.count
                    groups[i].parts[dest].items.insert(contentsOf: ids, at: position)
                }
            }
            groups[i].prune()
        }
    }

    mutating func remove(_ id: String) {
        guard let old = group(id), !old.permanent else { return }
        groups.removeAll { $0.id == id }
        bottom.remove(id)
        for i in columns.indices { columns[i].removeAll { $0 == id } }
        put(old.items, in: DesktopGroup.inbox)
    }

    var valid: Bool {
        let ids = Set(groups.map(\.id))
        let flat = columns.flatMap { $0 }
        let tagIDs = Set(tags.map(\.id))
        let entries = groups.flatMap(\.items)
        return DesktopOrganization().groups.allSatisfy { group($0.id)?.name == $0.name }
            && groups.allSatisfy { g in
                !g.parts.isEmpty && (g.ordinary || g.items.isEmpty)
                    && Set(g.parts.map(\.id)).count == g.parts.count
            }
            && entries.count == Set(entries).count && ids.count == groups.count && ids == Set(flat) && ids.count == flat.count
            && (2...8).contains(columns.count) && weights.count == columns.count && weights.allSatisfy { $0 > 0 && $0.isFinite }
            && bottom.isSubset(of: ids) && tags.count == tagIDs.count
            && labels.values.allSatisfy { Set($0).isSubset(of: tagIDs) }
    }
}

struct DesktopTagStyle: Codable, Equatable {
    enum Palette: String, Codable { case soft, system }
    var palette: Palette = .soft
    var showsDots = true
}

struct DesktopStyle: Codable, Equatable {
    var zoom = 100
    var gap = 16.0
    var margin = 22.0
    var radius = 22.0
    enum Material: String, Codable { case native, adjustable }
    enum Glass: String, Codable { case regular, clear }
    var material = Material.native
    var glass = Glass.regular
    var blur = 20.0
    var nativeBrightness = 0.0
    var adjustableBrightness = 0.0
    var enhancedEdges = false
    var brightness: Double {
        get { material == .native ? nativeBrightness : adjustableBrightness }
        set {
            if material == .native { nativeBrightness = newValue } else { adjustableBrightness = newValue }
        }
    }
    // Keep the original on-disk key and meaning for existing configurations.
    var density = 44.0
    var transparency: Double {
        get { 100 - density }
        set { density = 100 - newValue }
    }
    var valid: Bool {
        (80...180).contains(zoom) && (0...48).contains(gap) && (0...80).contains(margin)
            && (0...36).contains(radius) && (0...100).contains(density) && (0...64).contains(blur)
            && (-40...40).contains(nativeBrightness) && (-40...40).contains(adjustableBrightness)
    }
}

extension DesktopStyle {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        zoom = try c.decode(Int.self, forKey: .zoom)
        gap = try c.decode(Double.self, forKey: .gap)
        margin = try c.decode(Double.self, forKey: .margin)
        radius = try c.decode(Double.self, forKey: .radius)
        density = try c.decode(Double.self, forKey: .density)
        material = try c.decodeIfPresent(Material.self, forKey: .material) ?? .native
        glass = try c.decodeIfPresent(Glass.self, forKey: .glass) ?? .regular
        nativeBrightness = try c.decodeIfPresent(Double.self, forKey: .nativeBrightness) ?? 0
        adjustableBrightness = try c.decodeIfPresent(Double.self, forKey: .adjustableBrightness) ?? 0
        enhancedEdges = try c.decodeIfPresent(Bool.self, forKey: .enhancedEdges) ?? false
        blur = try c.decodeIfPresent(Double.self, forKey: .blur) ?? 28
    }
}

struct DesktopHoverSettings: Codable, Equatable, Sendable {
    var enabled = true
    var delay = 380
    var accelerate = true
    var size: DesktopPreviewSize = .roomy

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        delay = try values.decode(Int.self, forKey: .delay)
        accelerate = try values.decode(Bool.self, forKey: .accelerate)
        let name = try values.decodeIfPresent(String.self, forKey: .size)
        size = name.flatMap(DesktopPreviewSize.init(rawValue:)) ?? .roomy
    }

    func milliseconds(continuing: Bool) -> Int { continuing && accelerate ? 110 : delay }
}

struct DesktopSettings: Codable, Equatable {
    private(set) var hoverPreferences: DesktopHoverSettings?
    var hover: DesktopHoverSettings {
        get { hoverPreferences ?? .init() }
        set { hoverPreferences = newValue }
    }
    var version = 3
    var recentHours = 12
    var panelSize = CGSize(width: 400, height: 550)
    var valid: Bool {
        version == 3 && (1...168).contains(recentHours) && panelSize.width.isFinite && panelSize.height.isFinite
            && organization.valid && style.valid && (150...1000).contains(hover.delay)
    }
    var enabled = false
    var showHidden = false
    var showDisks = true
    var internalDisks = false
    var panelKey: ShortcutBinding?
    var revealKey: ShortcutBinding?
    var organization = DesktopOrganization()
    var display = "builtin"
    var style = DesktopStyle()
    private(set) var tagAppearance: DesktopTagStyle? = .init()
    var tagStyle: DesktopTagStyle {
        get { tagAppearance ?? DesktopTagStyle(palette: .system) }
        set { tagAppearance = newValue }
    }
    var arrivals: [String: Date] = [:]
    var needsInitialOrder = false

    mutating func index(_ entries: [DesktopItem], now: Date = Date()) {
        let first = arrivals.isEmpty
        let times = Dictionary(
            uniqueKeysWithValues: entries.map {
                ($0.id, arrivals[$0.id] ?? ($0.added == .distantPast && !first ? now : $0.added))
            })
        arrivals = times
        if needsInitialOrder {
            for i in organization.groups.indices {
                organization.groups[i].parts[0].items.sort { (times[$0] ?? .distantPast) < (times[$1] ?? .distantPast) }
            }
            needsInitialOrder = false
        }
        organization.reconcile(
            entries.sorted {
                let a = times[$0.id]!
                let b = times[$1.id]!
                return a == b ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : a < b
            }.map(\.id))
    }
}

private struct LegacyDesktop: Decodable {
    struct Group: Decodable {
        let id, name: String
        let collapsed: Bool
        let items: [String]
    }
    struct Organization: Decodable {
        let groups: [Group], columns: [[String]], tags: [DesktopTag], labels: [String: [String]]
    }
    let enabled, showHidden, showDisks, internalDisks: Bool
    let panelKey, revealKey: ShortcutBinding?
    let organization: Organization
    func upgrade() throws -> DesktopSettings {
        let old = organization
        guard old.groups.contains(where: { $0.id == DesktopGroup.disks && $0.items.isEmpty }),
            old.groups.contains(where: { $0.id == DesktopGroup.inbox }),
            old.groups.count == old.columns.flatMap({ $0 }).count,
            Set(old.groups.map(\.id)) == Set(old.columns.flatMap({ $0 }))
        else { throw DesktopError("原分组配置无效") }
        var next = DesktopSettings(
            enabled: enabled, showHidden: showHidden, showDisks: showDisks,
            internalDisks: internalDisks, panelKey: panelKey, revealKey: revealKey)
        var state = DesktopOrganization()
        state.groups.removeAll { $0.id == DesktopGroup.disks || $0.id == DesktopGroup.inbox }
        state.groups += old.groups.map {
            .init(id: $0.id, name: $0.name, collapsed: $0.collapsed, parts: [.init(items: $0.items)])
        }
        state.tags = old.tags
        state.labels = old.labels
        state.columns = old.columns
        state.resize(max(5, min(8, old.columns.count)))
        state.columns[state.columns.count - 1].insert(contentsOf: [DesktopGroup.search, DesktopGroup.recent], at: 0)
        next.tagStyle.palette = .system
        next.organization = state
        next.needsInitialOrder = true
        return next
    }
}

struct DesktopStore {
    let url: URL
    var backup: URL { url.appendingPathExtension("bak") }
    private struct Version: Decodable { let version: Int }
    func read(_ source: URL) throws -> DesktopSettings {
        let data = try Data(contentsOf: source)
        let decoder = JSONDecoder()
        let doc: DesktopSettings
        switch try decoder.decode(Version.self, from: data).version {
        case 1: doc = try decoder.decode(LegacyDesktop.self, from: data).upgrade()
        case 2: doc = try upgradeV2(data)
        case 3: doc = try decoder.decode(DesktopSettings.self, from: data)
        default: throw DesktopError("桌面助手配置版本不受支持")
        }
        guard doc.valid else { throw DesktopError("桌面助手配置无效") }
        return doc
    }
    // Preserve v2 identities and ordering, including the implicit first segment.
    private func upgradeV2(_ data: Data) throws -> DesktopSettings {
        typealias Object = [String: Any]
        guard var doc = try JSONSerialization.jsonObject(with: data) as? Object,
            var org = doc["organization"] as? Object, let columns = org["columns"] as? [[String]],
            let bottom = org["bottom"] as? [Int], bottom.allSatisfy(columns.indices.contains),
            var groups = org["groups"] as? [Object], var style = doc["style"] as? Object,
            let level = style["density"] as? Int, (0...2).contains(level)
        else { throw DesktopError("原分组配置无效") }
        for i in groups.indices {
            guard var parts = groups[i]["parts"] as? [Object] else { throw DesktopError("原分组配置无效") }
            for j in parts.indices { parts[j]["folded"] = false }
            groups[i]["parts"] = parts
        }
        org["groups"] = groups
        org["bottom"] = bottom.flatMap { columns[$0] }
        style["density"] = [48, 64, 82][level]
        doc["style"] = style
        doc["organization"] = org
        doc["version"] = 3
        doc["recentHours"] = 12
        doc["panelSize"] = [400, 550]
        return try JSONDecoder().decode(DesktopSettings.self, from: JSONSerialization.data(withJSONObject: doc))
    }
    func load() throws -> DesktopSettings {
        do { return try read(url) } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return .init() }
    }
    func save(_ next: DesktopSettings) throws {
        guard next.valid else { throw DesktopError("分组配置无效，本次更改未保存") }
        if FileManager.default.fileExists(atPath: url.path) {
            let previous = try read(url)
            let version = try JSONDecoder().decode(Version.self, from: Data(contentsOf: url)).version
            let legacy = url.appendingPathExtension("v\(version).bak")
            if version < 3 && !FileManager.default.fileExists(atPath: legacy.path) {
                try FileManager.default.copyItem(at: url, to: legacy)
            }
            try AppDataFile.write(previous, to: backup)
        }
        try AppDataFile.write(next, to: url)
    }
}
