import SwiftUI
import UniformTypeIdentifiers

struct PromptCanvas: NSViewRepresentable {
    @ObservedObject var owner: PromptController
    var edit: PromptLibraryEdit? = nil
    var enter: ((UUID) -> Void)? = nil

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = PromptTextView(frame: CGRect(origin: .zero, size: scroll.contentSize))
        view.enter = enter
        view.configure(owner, edit: edit)
        scroll.documentView = view
        if let origin = edit?.scroll {
            DispatchQueue.main.async { [weak view] in
                guard let view, let container = view.textContainer else { return }
                view.layoutManager?.ensureLayout(for: container)
                view.window?.makeFirstResponder(view)
                view.scroll(origin)
            }
        }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? PromptTextView)?.sync()
    }
}

enum PromptInk {
    static func color(_ index: Int) -> NSColor {
        let colors: [NSColor] = [.systemBlue, .systemTeal, .systemPurple, .systemOrange, .systemIndigo, .systemBrown]
        return colors[index % colors.count]
    }

    static let paper = adaptive(light: 0xDEEFEB, dark: 0x2B4140)
    static let source = adaptive(light: 0x116759, dark: 0xA2E5D8)
    static let nestedSource = adaptive(light: 0x274F4A, dark: 0xC3DCD6)
    static let badge = adaptive(light: 0xFFFFFF, dark: 0x122923, lightAlpha: 0.53, darkAlpha: 0.54)
    static let edge = adaptive(light: 0x207567, dark: 0x91CEC4)
    static let hover = adaptive(light: 0x16A791, dark: 0x8DE9DF, lightAlpha: 0.12, darkAlpha: 0.15)

    static let found = adaptive(light: 0xFFD139, dark: 0xFFDC53, lightAlpha: 0.36, darkAlpha: 0.22)
    static let currentHit = adaptive(light: 0xFF961F, dark: 0xFF962B, lightAlpha: 0.64, darkAlpha: 0.48)
    static let rail = adaptive(light: 0x54B983, dark: 0x64BD94)
    static let addition = adaptive(light: 0x126643, dark: 0xB2EACA)
    static let tint = adaptive(light: 0x148B53, dark: 0x46CA85, lightAlpha: 0.07, darkAlpha: 0.15)
    static let removal = adaptive(light: 0x747477, dark: 0xB2ACAE)
    static let strike = adaptive(light: 0xC45C56, dark: 0xEC8D87)

    static func adaptive(light: Int, dark: Int, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        }
    }
}

final class PromptLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    static let spacing: CGFloat = 7
    // Split the leading around the baseline instead of appending it below
    // the glyphs. The system caret, selection and rails all use this same box.
    nonisolated func layoutManager(_ manager: NSLayoutManager, shouldSetLineFragmentRect line: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect used: UnsafeMutablePointer<NSRect>, baselineOffset baseline: UnsafeMutablePointer<CGFloat>,
                       in container: NSTextContainer, forGlyphRange glyphs: NSRange) -> Bool {
        line.pointee.size.height += Self.spacing
        used.pointee.size.height += Self.spacing
        baseline.pointee += Self.spacing / 2
        return true
    }

    var composing = false
    var hover: NSRange?
    var search: (matches: PromptFindText.Matches, current: Int)?
    var references = [PromptReferenceRun]()
    var contours = [NSRange: PromptReferenceShape]()
    var contourWidth: CGFloat = 0
    var matched = Set<NSRange>()

    func configure(_ display: PromptDisplay, match: PromptMatch? = nil) {
        contours.removeAll(keepingCapacity: true)
        references = display.referenceRuns
        matched = []
        if let match {
            let hits = references.filter { NSIntersectionRange($0.ref.range, match.range).length > 0 }
            if let exact = hits.first(where: { $0.ref.source == match.source }) {
                matched.insert(exact.range)
            } else {
                for run in hits where run.ref.depth == 0 { matched.insert(run.range) }
            }
        }
    }

    override func drawBackground(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        if !composing { drawReferences(in: glyphs, at: origin) }
        super.drawBackground(forGlyphRange: glyphs, at: origin)
        guard let find = search, let container = textContainers.first else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let chars = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        for hit in find.matches.visible(in: chars) {
            let range = NSIntersectionRange(chars, hit.range)
            let matching = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let color = hit.index == find.current ? PromptInk.currentHit : PromptInk.found
            color.setFill()
            enumerateEnclosingRects(forGlyphRange: matching,
                                    withinSelectedGlyphRange: .init(location: NSNotFound, length: 0),
                                    in: container) { box, _ in
                let bounds = box.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: 0, dy: Self.spacing / 2)
                NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
            }
        }
    }

    // TextKit lays out the empty caret line separately, without calling the
    // line-fragment delegate. Give it the same vertical padding as a text line.
    override func setExtraLineFragmentRect(_ fragmentRect: NSRect, usedRect: NSRect, textContainer: NSTextContainer) {
        var line = fragmentRect, used = usedRect
        line.size.height += Self.spacing
        used.size.height += Self.spacing
        super.setExtraLineFragmentRect(line, usedRect: used, textContainer: textContainer)
    }
}

final class PromptTextView: PromptSourceView, NSTextViewDelegate {
    private enum Change: Int { case addition, removal }
    private static let change = NSAttributedString.Key("PromptChange")
    private static let rail = NSAttributedString.Key("PromptRail")
    private static let inlineAddition = NSAttributedString.Key("PromptInlineAddition")
    private nonisolated static let spacing = PromptLayoutManager.spacing
    weak var owner: PromptController?
    private let highlight = PromptHighlight()
    private var snapshot: PromptSnapshot?
    private var layout = PromptComposition([])
    private var rendered = ""
    private var syncInProgress = false
    weak var edit: PromptLibraryEdit?
    var enter: ((UUID) -> Void)?
    private var activeRange: NSRange?
    private var selection: NSRange { edit?.selection ?? owner?.selection ?? NSRange() }
    private var originalRange: NSRange?
    private var selectionAnchor: Int?
    private var lastJump = 0
    private var projection = PromptDisplay(PromptComposition([]), show: false)
    private var highlights: [PromptMatch] = []
    private var emphasized: PromptMatch.ID?
    private var marks = true
    private var hasChanges = false
    private var tracking: NSTrackingArea?
    private var hover: NSPopover?
    private var hoverIndex: Int?
    private let renderer = PromptBodyRenderer()

    override convenience init(frame: NSRect) {
        // Use one layout manager for editing, attachment hit testing and change markers.
        self.init(usingTextLayoutManager: false)
        let manager = PromptLayoutManager()
        manager.delegate = manager
        textContainer?.replaceLayoutManager(manager)
        isVerticallyResizable = false
        self.frame = frame
    }

    override var textContainerOrigin: NSPoint {
        // AppKit normally rounds the fractional inset down to a whole point.
        NSPoint(x: super.textContainerOrigin.x, y: textContainerInset.height)
    }

    func configure(_ owner: PromptController, edit: PromptLibraryEdit? = nil) {
        self.owner = owner
        self.edit = edit
        if let edit { edit.view = self } else { owner.textView = self }
        configurePromptText(inset: .init(width: 17, height: 13 - Self.spacing / 2))
        registerForDraggedTypes([.fileURL, .png, .tiff, .string])
        delegate = self
        setAccessibilityLabel("提示词正文")
        sync()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        snapshot = nil
        sync()
    }

    func sync() {
        guard let owner, !syncInProgress, !composing, !hasMarkedText() else { return }
        syncInProgress = true
        defer { syncInProgress = false }
        var doc = owner.document
        if let edit {
            doc.draft = edit.state.blocks
            if !edit.pictures.isEmpty { doc.pictures = (doc.pictures ?? [:]).merging(edit.pictures) { _, new in new } }
        }
        let next = PromptSnapshot(doc)
        let matches = edit == nil ? owner.matchesInDraft : []
        let emphasis: PromptMatch.ID?
        if edit == nil, case .match(let id) = owner.activeTarget { emphasis = id }
        else { emphasis = nil }
        let show = edit == nil && owner.showMarks
        let current = edit?.layout ?? owner.composition
        if snapshot != next || layout.references != current.references || layout.raw != current.raw || marks != show || rendered != string ||
            highlights != matches || emphasized != emphasis {
            if rendered != string || marks != show || layout.references != current.references || layout.atoms != current.atoms {
                emphasize(nil)
            }
            snapshot = next
            highlights = matches
            emphasized = emphasis
            marks = show
            layout = current
            projection = PromptDisplay(layout, show: marks)
            highlight.update(layout.raw, protected: layout.atoms.map(\.raw).filter { $0.length > 0 }) { [weak self] in
                self?.snapshot = nil
                self?.sync()
            }
            let result = renderer.render(layout, syntax: highlight.syntax, pictures: doc.pictures,
                                         appearance: effectiveAppearance, decorate: annotate)
            for removed in projection.removals {
                var attrs = PromptBodyRenderer.normal
                attrs[Self.change] = Change.removal.rawValue
                attrs[.foregroundColor] = PromptInk.removal
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attrs[.strikethroughColor] = PromptInk.strike
                let deletion = NSMutableAttributedString(string: removed.text, attributes: attrs)
                let at = removed.range.location
                // Separate the old and new list numbers without adding a copyable space.
                if at < result.length, removed.text.utf8.allSatisfy({ (48...57).contains($0) }),
                   (48...57).contains((result.string as NSString).character(at: at)),
                   result.attribute(Self.change, at: at, effectiveRange: nil) as? Int == Change.addition.rawValue {
                    deletion.addAttribute(.kern, value: 2, range: .init(location: deletion.length - 1, length: 1))
                }
                result.insert(deletion, at: at)
            }
            if hasChanges { styleChanges(in: result) }
            textStorage?.setAttributedString(result)
            (layoutManager as? PromptLayoutManager)?.configure(projection, match: matches.first { $0.id == emphasis })
            typingAttributes = PromptBodyRenderer.normal
            rendered = result.string
            needsDisplay = true
        }
        let r = projection.displayRange(layout.normalized(selection))
        if selectedRange() != r {
            selectionAnchor = nil
            setSelectedRange(r)
        }
        if edit == nil, lastJump != owner.jump {
            lastJump = owner.jump
            if owner.revealChange, let first = projection.removals.first, first.range.location < r.location {
                // Keep the caret on live text but reveal the beginning of a long deletion.
                scrollRangeToVisible(.init(location: first.range.location, length: 1))
            } else { scrollRangeToVisible(r) }
        }
    }

    private func annotate(_ result: NSMutableAttributedString) {
        for hit in highlights {
            let active = emphasized == hit.id
            let color = PromptInk.color(hit.sourceIndex)
            let r = hit.range.clipped(to: layout.length)
            guard r.length > 0, Range(r, in: layout.raw) != nil else { continue }
            result.addAttributes([.underlineStyle: active ? NSUnderlineStyle.thick.rawValue : NSUnderlineStyle.single.rawValue,
                                  .underlineColor: color.withAlphaComponent(active ? 0.94 : 0.62)], range: r)
        }
        hasChanges = !projection.removals.isEmpty
        if marks {
            for span in layout.spans {
                for edit in layout.blocks[span.index].marks ?? [] where edit.removed == nil {
                    let r = edit.range.clipped(to: span.range.length).shifted(span.range.location)
                    guard r.length > 0 else { continue }
                    result.addAttribute(Self.change, value: Change.addition.rawValue, range: r)
                    hasChanges = true
                }
            }
        }
    }

    // Classify logical lines after collapsing attachments and inserting display-only deletions.
    // Soft wrapping must never change an inline edit into a paragraph marker.
    private func styleChanges(in result: NSMutableAttributedString) {
        let text = result.string as NSString
        let all = NSRange(location: 0, length: text.length)
        let nonSpace = CharacterSet.whitespacesAndNewlines.inverted
        func uniformChange(_ range: NSRange) -> Int? {
            guard range.length > 0 else { return nil }
            var run = NSRange()
            let kind = result.attribute(Self.change, at: range.location, longestEffectiveRange: &run, in: range) as? Int
            return run == range ? kind : nil
        }
        text.enumerateSubstrings(in: all, options: [.byLines, .substringNotRequired]) { _, line, enclosing, _ in
            let first = text.rangeOfCharacter(from: nonSpace, range: line)
            if first.location == NSNotFound {
                // Only a real edited line (including its terminator) owns a rail.
                // An unchanged blank line separates runs. TextKit's extra caret line has no characters.
                guard let kind = uniformChange(enclosing) else { return }
                result.addAttribute(Self.rail, value: kind, range: enclosing)
                result.removeAttribute(.strikethroughStyle, range: enclosing)
                return
            }
            let last = text.rangeOfCharacter(from: nonSpace, options: .backwards, range: line)
            let content = NSUnionRange(first, last)
            if uniformChange(content) == Change.addition.rawValue {
                result.addAttribute(Self.rail, value: Change.addition.rawValue, range: line)
                return
            }
            result.enumerateAttribute(Self.change, in: content) { kind, run, _ in
                guard kind as? Int == Change.addition.rawValue,
                      text.rangeOfCharacter(from: nonSpace, range: run).location != NSNotFound else { return }
                result.addAttributes([.foregroundColor: PromptInk.addition, Self.inlineAddition: true], range: run)
            }
        }
        result.removeAttribute(Self.change, range: all)
    }

    override func draw(_ dirtyRect: NSRect) {
        // NSTextView clips to the text container, excluding the gutter. Draw beneath its selection and marked text.
        if hasChanges {
            let rects = changeRects()
            NSGraphicsContext.saveGraphicsState()
            for (rails, color) in [(rects.added, PromptInk.rail), (rects.removed, PromptInk.strike.withAlphaComponent(0.82))] {
                color.setFill()
                for rect in rails {
                    NSBezierPath(roundedRect: rect, xRadius: 1.25, yRadius: 1.25).fill()
                }
            }
            PromptInk.tint.setFill()
            for rect in rects.inline {
                NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        let manager = layoutManager as? PromptLayoutManager
        manager?.composing = hasMarkedText()
        if edit == nil, case .reference(let id) = owner?.activeTarget {
            manager?.hover = manager?.references.first { $0.ref.id == id }?.range
        } else { manager?.hover = activeRange }
        if edit == nil, let find = owner?.find, find.count > 0, !hasMarkedText() {
            manager?.search = (find.matches, find.current)
        }
        super.draw(dirtyRect)
        manager?.search = nil
    }

    func changeRects() -> (added: [NSRect], removed: [NSRect], inline: [NSRect]) {
        guard hasChanges, let storage = textStorage, storage.length > 0,
              let manager = layoutManager, let container = textContainer else { return ([], [], []) }
        let origin = textContainerOrigin
        let visible = visibleRect.insetBy(dx: 0, dy: -Self.spacing).offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = manager.glyphRange(forBoundingRect: visible, in: container)
        var added = [NSRect](), removed = [NSRect](), inline = [NSRect]()
        var rail: (kind: Int, rect: NSRect)?
        func finishRail() {
            guard let current = rail else { return }
            if current.kind == Change.addition.rawValue { added.append(current.rect) }
            else { removed.append(current.rect) }
            rail = nil
        }
        manager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, line, _ in
            let range = manager.characterRange(forGlyphRange: line, actualGlyphRange: nil)
            guard range.length > 0 else { return }
            let y = origin.y + used.minY
            let kind = storage.attribute(Self.rail, at: range.location, effectiveRange: nil) as? Int
            if kind != rail?.kind { finishRail() }
            if let kind {
                let rect = NSRect(x: origin.x - 7, y: y, width: 2.5, height: used.height)
                rail = (kind, rail?.rect.union(rect) ?? rect)
                return
            }
            storage.enumerateAttribute(Self.inlineAddition, in: range) { added, run, _ in
                guard added != nil else { return }
                let glyphs = manager.glyphRange(forCharacterRange: run, actualCharacterRange: nil)
                manager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: .init(location: NSNotFound, length: 0),
                                                in: container) { rect, _ in
                    inline.append(NSRect(x: origin.x + rect.minX, y: y + Self.spacing / 2,
                                         width: rect.width, height: used.height - Self.spacing))
                }
            }
        }
        finishRail()
        return (added, removed, inline)
    }

    override var mentionTitle: String { "插入提示词" }

    override func mentionSearch() -> PromptReferenceSearch? {
        guard let owner, string == rendered else { return nil }
        if let edit { return PromptReferenceSearch(edit: edit, document: owner.document, frequency: owner.frequency.scores()) }
        return PromptReferenceSearch(owner: owner)
    }

    override func acceptMention(_ id: UUID, range: NSRange) {
        guard let owner, rendered == string, let text = owner.library.bodies[id], !text.isEmpty else { return }
        let raw = projection.rawRange(range)
        guard projection.displayRange(raw) == range else { return }
        if let edit {
            guard !edit.excluded.contains(id) else { return }
            edit.insert(id, replacing: raw)
            owner.frequency.record(id)
        }
        else { owner.insertReference(id, range: raw) }
        sync()
    }

    func refreshPictures() {
        guard !layout.atoms.isEmpty else { return }
        renderer.resetPictures()
        snapshot = nil
        sync()
    }

    override func travel(redo: Bool) {
        if let edit { edit.undo(redo: redo) }
        else if redo { owner?.redoDraft() }
        else { owner?.undoDraft() }
        sync()
        scrollRangeToVisible(selectedRange())
    }

    private func type(_ text: String, range: NSRange, typing: Bool = false) {
        let r = layout.normalized(range)
        let merge = typing && !layout.links.contains { NSIntersectionRange(r, $0.range).length > 0 }
        if let edit { edit.replace(r, with: text, typing: merge) }
        else { owner?.type(text, range: r, typing: merge) }
    }

    // A label occupies a glyph but no raw characters. Dragging just across
    // that glyph must select its whole direct reference too.
    private func editableRange(_ visible: NSRange) -> NSRange {
        var r = projection.rawRange(visible)
        for atom in projection.atoms where NSLocationInRange(atom.display, visible) {
            if case .reference(let ref) = atom.kind { r = NSUnionRange(r, ref.range) }
        }
        return layout.normalized(r, towardLeft: visible.location < projection.displayRange(selection).location)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let owner, !syncInProgress, !hasMarkedText(), !composing, rendered == string else { return }
        validateMention()
        selectionAnchor = nil
        let r = editableRange(selectedRange())
        if !layout.links.isEmpty, projection.displayRange(r) != selectedRange(),
           !projection.removals.contains(where: { NSLocationInRange(selectedRange().location, $0.range) }) {
            setSelectedRange(projection.displayRange(r))
            return
        }
        if selectedRange().length > 0 && r.length == 0 {
            // A selection made entirely of deleted text has no editable range.
            setSelectedRange(projection.displayRange(r))
            return
        }
        if selectedRange().length == 0, let removal = projection.removals.first(where: {
            NSLocationInRange(selectedRange().location, $0.range)
        }) {
            let towardLeft = selectedRange().location < projection.displayRange(selection).location
            let adjusted = towardLeft && r.location > 0
                ? (layout.raw as NSString).rangeOfComposedCharacterSequence(at: r.location - 1).location : r.location
            let target = projection.displayRange(.init(location: adjusted, length: 0)).location
            if target != selectedRange().location {
                setSelectedRange(.init(location: towardLeft ? target : NSMaxRange(removal.range), length: 0))
                return
            }
        }
        if let edit { edit.select(r) }
        else if owner.selection != r {
            owner.history.breakGroup()
            owner.selection = r
        }
    }

    // AppKit can otherwise extend into a display-only deletion and repeatedly
    // collapse back to the same raw selection. Move one editable unit at a time.
    private func extendSelection(backwards: Bool) -> Bool {
        guard !projection.removals.isEmpty || !layout.links.isEmpty, !hasMarkedText(), !composing, string == rendered else { return false }
        let current = projection.rawRange(selectedRange())
        let anchor = selectionAnchor ?? (backwards ? NSMaxRange(current) : current.location)
        let edge = anchor == current.location ? NSMaxRange(current) : current.location
        let index = backwards ? edge - 1 : edge
        guard index >= 0, index < layout.length else { return true }
        let unit = layout.links.first { NSLocationInRange(index, $0.range) }?.range
            ?? layout.atoms.first { NSLocationInRange(index, $0.raw) }?.raw
            ?? (layout.raw as NSString).rangeOfComposedCharacterSequence(at: index)
        let next = backwards ? unit.location : NSMaxRange(unit)
        let range = NSRange(location: min(anchor, next), length: abs(next - anchor))
        setSelectedRange(projection.displayRange(range))
        selectionAnchor = range.length > 0 ? anchor : nil
        scrollRangeToVisible(projection.displayRange(.init(location: next, length: 0)))
        return true
    }

    override func moveLeftAndModifySelection(_ sender: Any?) {
        if !extendSelection(backwards: true) { super.moveLeftAndModifySelection(sender) }
    }

    override func moveRightAndModifySelection(_ sender: Any?) {
        if !extendSelection(backwards: false) { super.moveRightAndModifySelection(sender) }
    }

    private func adjacent(backwards: Bool, deleting: Bool) -> Bool {
        guard !hasMarkedText(), !composing, rendered == string, selection.length == 0,
              let link = layout.links.first(where: {
                  (backwards ? NSMaxRange($0.range) : $0.range.location) == selection.location
              }) else { return false }
        if deleting {
            type("", range: link.range)
            sync()
        } else {
            let offset = backwards ? link.range.location : NSMaxRange(link.range)
            setSelectedRange(projection.displayRange(NSRange(location: offset, length: 0)))
        }
        scrollRangeToVisible(selectedRange())
        return true
    }

    override func moveLeft(_ sender: Any?) {
        if !adjacent(backwards: true, deleting: false) { super.moveLeft(sender) }
    }

    override func moveRight(_ sender: Any?) {
        if !adjacent(backwards: false, deleting: false) { super.moveRight(sender) }
    }

    override func deleteBackward(_ sender: Any?) {
        if !adjacent(backwards: true, deleting: true) { super.deleteBackward(sender) }
    }

    override func deleteForward(_ sender: Any?) {
        if !adjacent(backwards: false, deleting: true) { super.deleteForward(sender) }
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange,
                  replacementString: String?) -> Bool {
        if !syncInProgress && originalRange == nil { originalRange = affectedCharRange }
        return true
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if originalRange == nil {
            originalRange = replacementRange.location == NSNotFound ? self.selectedRange() : replacementRange
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func commitInput() {
        guard !syncInProgress, !composing, !hasMarkedText(), owner != nil else { return }
        let original = originalRange
        originalRange = nil
        guard rendered != string || (original?.length ?? 0) > 0 else { return }
        let old = rendered as NSString, new = string as NSString
        let (changed, replacement) = promptChange(from: old, to: new, replacing: original)
        let range = editableRange(changed)
        if range.length == 0 && replacement.isEmpty && old.length > new.length {
            // Backspace at the right of a deleted run acts on the previous live character.
            if range.location > 0 {
                let r = projection.composition.displayRange(range)
                let before = layout.rawRange(.init(location: max(0, r.location - 1), length: 1))
                let previous = (layout.raw as NSString).rangeOfComposedCharacterSequences(for: before)
                type("", range: previous, typing: true)
            }
        } else {
            type(replacement, range: range, typing: true)
        }
        sync()
        scrollRangeToVisible(selectedRange())
        updateMention()
    }

    override func copyFromKeyboard(to board: NSPasteboard, toast: OperationFeedback) {
        _ = copySelection(to: board, toast: toast)
    }

    private func copySelection(to board: NSPasteboard = .general, toast: OperationFeedback? = nil) -> Bool {
        guard let owner else { return false }
        guard selection.length > 0 else {
            toast?.show(edit == nil ? "请先选择文字，⌘Enter 可复制全文" : "请先选择文字")
            return false
        }
        guard let edit else { return owner.copyDraft(to: board, toast: toast) }
        let raw = (layout.raw as NSString).substring(with: selection)
        return owner.copy(raw, id: edit.id, to: board, additionalPictures: edit.pictures, toast: toast)
    }

    override func copy(_ sender: Any?) { _ = copySelection() }
    override func cut(_ sender: Any?) {
        guard copySelection() else { return }
        type("", range: selection)
        sync()
    }
    override func paste(_ sender: Any?) { endMention(); receive(.general, at: nil) }
    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let point = convert(sender.draggingLocation, from: nil)
        return receive(sender.draggingPasteboard, at: characterIndexForInsertion(at: point))
    }

    @discardableResult
    func receive(_ board: NSPasteboard, at index: Int?) -> Bool {
        guard let owner else { return false }
        let range = index.map { editableRange(.init(location: $0, length: 0)) } ?? selection
        var paths = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .filter { renderer.image($0.path, pixels: 112) != nil }.map(\.path)
        if paths.isEmpty, let data = board.data(forType: .png) ?? board.data(forType: .tiff),
           let bitmap = NSBitmapImageRep(data: data), let png = bitmap.representation(using: .png, properties: [:]) {
            let folder = owner.store.url.deletingLastPathComponent().appendingPathComponent("PromptImages")
            let file = folder.appendingPathComponent(UUID().uuidString + ".png")
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try png.write(to: file, options: .atomic)
                paths = [file.path]
            } catch { owner.issue = "无法保存粘贴的图片"; return false }
        }
        if !paths.isEmpty {
            var tokens = ""
            var images = [String: String]()
            for path in paths {
                let token = "⟦图:\(UUID().uuidString)⟧"
                images[token] = path
                tokens += token
            }
            if let edit { edit.replace(range, with: tokens, images: images) }
            else {
                owner.change { doc in
                    doc.pictures = (doc.pictures ?? [:]).merging(images) { _, new in new }
                    doc.draft = layout.splice(range, with: [.init(text: tokens)])
                }
                owner.select(.init(location: range.location + tokens.utf16.count, length: 0))
            }
        } else if let plain = board.string(forType: .string) {
            type(plain, range: range)
        } else { return false }
        sync()
        return true
    }

    private func rect(at i: Int) -> NSRect {
        guard let lm = layoutManager, let tc = textContainer else { return .zero }
        let offset = textContainerOrigin
        if i >= string.utf16.count {
            if lm.extraLineFragmentTextContainer != nil {
                return lm.extraLineFragmentRect.offsetBy(dx: offset.x, dy: offset.y)
            }
            guard i > 0 else { return .zero }
            let last = rect(at: i-1)
            return NSRect(x: last.maxX, y: last.minY, width: 1, height: last.height)
        }
        let r = lm.glyphRange(forCharacterRange: .init(location: i, length: 1), actualCharacterRange: nil)
        return lm.boundingRect(forGlyphRange: r, in: tc).offsetBy(dx: offset.x, dy: offset.y)
    }

    private func character(at point: NSPoint) -> Int? {
        guard let manager = layoutManager, let container = textContainer else { return nil }
        let origin = textContainerOrigin
        let glyph = manager.glyphIndex(for: NSPoint(x: point.x - origin.x, y: point.y - origin.y), in: container)
        guard glyph < manager.numberOfGlyphs else { return nil }
        let index = manager.characterIndexForGlyph(at: glyph)
        return rect(at: index).contains(point) ? index : nil
    }

    var isUnderPointer: Bool {
        guard let window else { return false }
        return visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    func reveal(_ target: PromptDraftRow.ID) -> Bool {
        guard edit == nil, !hasMarkedText(), let owner,
              owner.draftRows.contains(where: { $0.id == target }) else { return false }
        let range: NSRange
        switch target {
        case .reference(let id):
            guard let run = (layoutManager as? PromptLayoutManager)?.references.first(where: { $0.ref.id == id })
            else { return false }
            range = run.range
        case .match(let id):
            guard highlights.contains(where: { $0.id == id }) else { return false }
            range = projection.displayRange(id.range)
        }
        guard range.length > 0, NSMaxRange(range) <= string.utf16.count else { return false }
        scrollRangeToVisible(NSRange(location: range.location, length: 1))
        return true
    }

    func draftTarget(at index: Int) -> PromptDraftRow.ID? {
        guard edit == nil, !hasMarkedText(), index >= 0, index < string.utf16.count else { return nil }
        if let (ref, _) = reference(at: index) { return .reference(ref.id) }
        let raw = projection.rawRange(NSRange(location: index, length: 1))
        guard raw.length > 0, let hit = highlights.first(where: { NSLocationInRange(raw.location, $0.range) })
        else { return nil }
        return .match(hit.id)
    }

    private func reference(at index: Int) -> (PromptOccurrence, NSRange)? {
        guard let manager = layoutManager as? PromptLayoutManager,
              let run = manager.references.last(where: { NSLocationInRange(index, $0.range) }) else { return nil }
        return (run.ref, run.range)
    }

    private func emphasize(_ hit: (PromptOccurrence, NSRange)?) {
        guard activeRange != hit?.1 else { return }
        activeRange = hit?.1
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard !hasMarkedText(), !event.modifierFlags.contains(.shift), let i = character(at: point),
              let (hit, _) = reference(at: i),
              let direct = layout.links.first(where: { NSLocationInRange(hit.range.location, $0.range) }),
              let id = layout.blocks[direct.index].source else { super.mouseDown(with: event); return }
        let visible = projection.displayRange(direct.range)
        let saved = selectedRange()
        super.mouseDown(with: event)
        guard let end = NSApp.currentEvent, end.type == .leftMouseUp, end.window === window,
              abs(end.locationInWindow.x - event.locationInWindow.x) < 4,
              abs(end.locationInWindow.y - event.locationInWindow.y) < 4 else { return }
        if i == visible.location || event.clickCount == 2 {
            setSelectedRange(saved)
            if let enter { enter(id) }
            else if let item = owner?.library.entries[id] { owner?.present(.editor(item)) }
        } else {
            setSelectedRange(visible)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func show(_ view: NSView, at rect: NSRect) {
        hover?.close()
        let vc = NSViewController()
        vc.view = view
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        pop.show(relativeTo: rect, of: self, preferredEdge: .maxY)
        hover = pop
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let p = convert(event.locationInWindow, from: nil)
        let index = character(at: p)
        if edit == nil {
            let target = index.flatMap { draftTarget(at: $0) }
            if owner?.hoveredTarget != target { owner?.hoveredTarget = target }
        } else {
            emphasize(index.flatMap { reference(at: $0) })
        }
        let atom = projection.atoms.first { $0.display == index }
        guard hoverIndex != atom?.display else { return }
        hover?.close()
        hoverIndex = atom?.display
        guard let atom, case .picture(let key) = atom.kind, let path = edit?.pictures[key] ?? owner?.document.pictures?[key],
              let image = renderer.image(path, pixels: 960) else { return }
        let ratio = min(440/image.size.width, 300/image.size.height, 1)
        let preview = NSImageView(image: image)
        preview.frame.size = NSSize(width: image.size.width*ratio, height: image.size.height*ratio)
        show(preview, at: rect(at: atom.display))
    }
    override func mouseExited(with event: NSEvent) {
        emphasize(nil)
        if edit == nil { owner?.hoveredTarget = nil }
        hoverIndex = nil
        hover?.close()
        super.mouseExited(with: event)
    }
}

extension NSTextView {
    func configurePromptText(inset: NSSize) {
        drawsBackground = false
        isRichText = true
        allowsUndo = false
        importsGraphics = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        maxSize = .init(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainerInset = inset
        textContainer?.containerSize = NSSize(width: bounds.width, height: CGFloat.greatestFiniteMagnitude)
        textContainer?.widthTracksTextView = true
    }

    func promptChange(from old: NSString, to new: NSString, replacing original: NSRange? = nil) -> (NSRange, String) {
        // Preserve the actual input span even when the inserted text happens
        // to match a struck-through prefix or a read-only reference.
        if let r = original, r == r.clipped(to: old.length), new.length >= old.length - r.length {
            let count = new.length - old.length + r.length
            if old.substring(to: r.location) == new.substring(to: r.location),
               old.substring(from: NSMaxRange(r)) == new.substring(from: r.location + count) {
                return (r, new.substring(with: NSRange(location: r.location, length: count)))
            }
        }
        let selected = selectedRange()
        var start = 0, tail = 0
        // Anchor the diff at the actual insertion point, including repeated text.
        while start < min(old.length, new.length, selected.location), old.character(at: start) == new.character(at: start) { start += 1 }
        if start < old.length { start = old.rangeOfComposedCharacterSequence(at: start).location }
        while tail < min(old.length, new.length) - start,
              old.character(at: old.length - 1 - tail) == new.character(at: new.length - 1 - tail) { tail += 1 }
        while tail > 0 && (old.rangeOfComposedCharacterSequence(at: old.length-tail).location != old.length-tail ||
                            new.rangeOfComposedCharacterSequence(at: new.length-tail).location != new.length-tail) { tail -= 1 }
        return (NSRange(location: start, length: old.length - start - tail),
                new.substring(with: NSRange(location: start, length: new.length - start - tail)))
    }

}
