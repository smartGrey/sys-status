import Foundation

/// The local library's enabled links. This index never participates in AI disclosure decisions.
struct PromptRelations {
    enum Filter: String, CaseIterable {
        case linked = "有关联", independent = "独立", automatic = "允许 AI 参考", manual = "仅手动"
        case untagged = "无标签"
    }

    struct Link: Hashable {
        let from: UUID
        let to: UUID
    }

    struct Trace {
        let focus: UUID
        let sources: Set<UUID>
        let users: Set<UUID>

        func contains(_ id: UUID) -> Bool {
            id == focus || sources.contains(id) || users.contains(id)
        }

        // An edge between two highlighted nodes can bypass the focus entirely.
        func contains(_ link: Link) -> Bool {
            link.from == focus || link.to == focus || sources.contains(link.from) || users.contains(link.to)
        }
    }

    private(set) var sources: [UUID: [UUID]] = [:]
    private(set) var users: [UUID: [UUID]] = [:]
    private(set) var counts: [Link: Int] = [:]
    private(set) var members: [Filter: Set<UUID>] = [:]
    private(set) var independent: [UUID] = []
    private(set) var groups: [PromptRelationGroup] = []

    init(_ library: PromptLibrary, order: [UUID]) {
        guard !library.invalid else { return }
        for id in order {
            guard let item = library.entries[id] else { continue }
            members[item.allowsAIReference ? .automatic : .manual, default: []].insert(id)
            if item.tags.isEmpty { members[.untagged, default: []].insert(id) }
            for block in item.blocks where block.enabled {
                guard let target = block.source else { continue }
                let link = Link(from: id, to: target)
                counts[link, default: 0] += 1
                guard counts[link] == 1 else { continue }
                sources[id, default: []].append(target)
                users[target, default: []].append(id)
            }
        }
        let linked = Set(sources.keys).union(users.keys)
        independent = order.filter { !linked.contains($0) }
        members[.linked] = linked
        members[.independent] = Set(independent)

        // Document order is independent of search, display sort and timestamp changes.
        var remaining = linked
        for id in order where remaining.remove(id) != nil {
            var component = [id]
            var cursor = 0
            while cursor < component.count {
                let next = component[cursor]
                cursor += 1
                for neighbor in (sources[next] ?? []) + (users[next] ?? []) where remaining.remove(neighbor) != nil {
                    component.append(neighbor)
                }
            }
            groups.append(PromptRelationGroup(component, sources: sources, users: users))
        }
    }

    func trace(_ id: UUID) -> Trace {
        func reachable(_ links: [UUID: [UUID]]) -> Set<UUID> {
            var seen = Set<UUID>()
            var stack = [id]
            while let current = stack.popLast() {
                for next in links[current] ?? [] where seen.insert(next).inserted { stack.append(next) }
            }
            return seen
        }
        return Trace(focus: id, sources: reachable(sources), users: reachable(users))
    }

    func summary(_ id: UUID) -> String {
        let path = trace(id)
        func count(_ prefix: String, _ suffix: String, _ total: Int, _ direct: Int) -> String {
            prefix + "\(total) 条" + suffix + (total > direct ? "（直接 \(direct)）" : "")
        }
        let using = count("引用 ", "", path.sources.count, sources[id]?.count ?? 0)
        let used = count("被 ", "引用", path.users.count, users[id]?.count ?? 0)
        return using + "  ·  " + used
    }
}

/// One connected component of the acyclic library. Reserve a lane through each
/// intermediate column for a long link so its path never runs behind a node.
struct PromptRelationGroup: Identifiable {
    typealias Link = PromptRelations.Link
    enum Slot: Hashable {
        case node(UUID)
        case lane(Link)
    }
    let id: UUID
    let columns: [[Slot]]
    let links: [Link]
    let nodes: [UUID]

    init(_ component: [UUID], sources: [UUID: [UUID]], users: [UUID: [UUID]]) {
        id = component[0]
        nodes = component
        var incoming = Dictionary(uniqueKeysWithValues: component.map { ($0, users[$0]?.count ?? 0) })
        var queue = component.filter { incoming[$0] == 0 }
        var depth: [UUID: Int] = [:]
        var cursor = 0
        while cursor < queue.count {
            let current = queue[cursor]
            cursor += 1
            for next in sources[current] ?? [] {
                depth[next] = max(depth[next, default: 0], depth[current, default: 0] + 1)
                incoming[next, default: 0] -= 1
                if incoming[next] == 0 { queue.append(next) }
            }
        }
        var layers = Array(repeating: [Slot](), count: (depth.values.max() ?? 0) + 1)
        var edges: [Link] = []
        for node in queue {
            let start = depth[node] ?? 0
            layers[start].append(.node(node))
            for child in sources[node] ?? [] {
                let edge = Link(from: node, to: child)
                edges.append(edge)
                for level in (start + 1)..<(depth[child] ?? start + 1) {
                    layers[level].append(.lane(edge))
                }
            }
        }
        // Stable barycentric sweeps keep siblings together and reduce crossings.
        func reorder(_ index: Int, toward step: Int) {
            let adjacent = layers[index + step]
            let positions = Dictionary(uniqueKeysWithValues: adjacent.enumerated().map { ($1, Double($0)) })
            func score(_ slot: Slot) -> Double {
                let ranks: [Double]
                switch slot {
                case .node(let node):
                    let neighbors = step < 0 ? users[node] : sources[node]
                    ranks = (neighbors ?? []).compactMap { other in
                        let edge = step < 0 ? Link(from: other, to: node) : Link(from: node, to: other)
                        return positions[.node(other)] ?? positions[.lane(edge)]
                    }
                case .lane(let link):
                    return positions[.node(step < 0 ? link.from : link.to)] ?? positions[slot] ?? 0
                }
                return ranks.isEmpty ? Double(adjacent.count) : ranks.reduce(0, +) / Double(ranks.count)
            }
            layers[index] = layers[index].map { ($0, score($0)) }.sorted { $0.1 < $1.1 }.map(\.0)
        }
        for level in layers.indices.dropLast().reversed() { reorder(level, toward: 1) }
        for level in layers.indices.dropFirst() { reorder(level, toward: -1) }
        columns = layers
        links = edges
    }

    struct Layout {
        var nodes: [UUID: CGRect] = [:]
        var lanes: [Link: [CGRect]] = [:]
        let size: CGSize
        let nodeSize: CGSize
        let gap: CGFloat
        let spacing: CGFloat
    }

    func layout(width: CGFloat) -> Layout {
        let count = CGFloat(columns.count)
        let gap = min(82, max(52, width * 0.10))
        let w = min(188, max(132, floor((width - gap * (count - 1)) / count)))
        let h: CGFloat = 48
        let pitch = h + 18
        let content = w * count + gap * (count - 1)
        let height = CGFloat(columns.map(\.count).max() ?? 1) * pitch - 18
        var result = Layout(size: CGSize(width: max(width, content), height: height),
                            nodeSize: CGSize(width: w, height: h), gap: gap, spacing: pitch - h)
        for (level, column) in columns.enumerated() {
            let x = floor((result.size.width - content) / 2) + CGFloat(level) * (w + gap)
            let top = (height - (CGFloat(column.count) * pitch - 18)) / 2
            for (row, slot) in column.enumerated() {
                let frame = CGRect(x: x, y: top + CGFloat(row) * pitch, width: w, height: h)
                switch slot {
                case .node(let id): result.nodes[id] = frame
                case .lane(let link): result.lanes[link, default: []].append(frame)
                }
            }
        }
        return result
    }
}
