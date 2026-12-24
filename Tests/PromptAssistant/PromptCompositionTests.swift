import AppKit
import XCTest
@testable import StatusBarCore

final class PromptCompositionTests: XCTestCase {
    func testEverySelectionAcrossParagraphs() {
        let shape = PromptComposition([.init(text: "甲乙"), .init(text: "丙丁"), .init(text: "戊己", inline: true)])
        XCTAssertEqual(shape.raw, "甲乙\n丙丁戊己")
        for start in 0...shape.length {
            for end in start...shape.length {
                let range = NSRange(location: start, length: end-start)
                for replacement in ["", "中文"] {
                    let next = shape.splice(range, with: replacement.isEmpty ? [] : [.init(text: replacement)])
                    XCTAssertEqual(PromptComposition(next).raw, (shape.raw as NSString).replacingCharacters(in: range, with: replacement),
                                   "range \(range), text \(replacement)")
                    XCTAssertEqual(Set(next.map(\.id)).count, next.count)
                }
            }
        }
    }

    func testVisibleOffsetsAndAtomicPictures() throws {
        let doc = PromptComposition([.init(text: "🍏字{{项目}}⟦图:A-B⟧"), .init(text: "隐藏", enabled: false), .init(text: "{{项目}}")])
        XCTAssertEqual(doc.atoms.map(\.display), [9])
        XCTAssertEqual(doc.displayRange(doc.full).length, 17)
        for atom in doc.atoms {
            XCTAssertEqual(doc.rawRange(.init(location: atom.display, length: 1)), atom.raw)
            XCTAssertEqual(doc.displayRange(atom.raw).length, 1)
        }
        XCTAssertEqual(doc.rawRange(doc.displayRange(doc.full)), doc.full)
    }

    func testInlineInsertionAndEditingAfterLink() throws {
        var doc = PromptDocument()
        let a = PromptEntry(title: "甲", blocks: [.init(text:"甲乙丙丁")])
        let b = PromptEntry(title: "乙", blocks: [.init(text:"中间")])
        doc.entries = [a,b]
        doc.draft = a.blocks
        let layout = PromptComposition(doc.draft, library: PromptLibrary(doc.entries))
        doc.draft = layout.splice(.init(location: 2, length: 0), with: [.init(source: b.id)])
        try doc.validate()
        XCTAssertEqual(doc.composition.raw, "甲乙中间丙丁")
        XCTAssertEqual(doc.draft.compactMap(\.source), [b.id])
        doc.type("末尾", in:.init(location:5,length:1))
        XCTAssertEqual(doc.composition.raw, "甲乙中间丙末尾")
        XCTAssertEqual(doc.entries[0].blocks.first?.text, "甲乙丙丁")
    }

    func testCharacterLevelDiff() {
        var block = PromptBlock(text: "换到周视图。保持交互。")
        block.replace(.init(location: 6, length: 4), with: "保留拖拽", ai: false)
        block.revise(.init(location: 0, length: block.text.utf16.count), to: "切换到周视图。保留拖拽。🌳")
        XCTAssertEqual(block.text, "切换到周视图。保留拖拽。🌳")
        let changed = (block.marks ?? []).map { (block.text as NSString).substring(with: $0.range) }
        XCTAssertEqual(changed, ["切","🌳"])
        block.replace(.init(location: 0, length: 1), with: "转", ai: false)
        block.revise(.init(location: 0, length: 1), to: "")
        XCTAssertTrue(block.marks?.contains(where: { $0.removed == "转" }) == true)
    }

    func testWholeLineEditsKeepTheSurvivingListMarkers() {
        let heading = "已经聊定的几点：\n\n"
        let first = "- 自用工具，不用考虑给别人用。"
        let second = "- 形态：在浏览器里打开（本地网页）。"
        let third = "- 要能写日记。"
        for newline in ["\n", "\r\n"] {
            let full = heading + [first, second, third].joined(separator: newline)
            for (prefix, deleted, suffix) in [
                (heading, first + newline, second + newline + third),
                (heading + first + newline, second + newline, third),
                (heading, first + newline + second + newline, third),
                (heading + first + newline + second, newline + third, "")
            ] {
                let kept = prefix + suffix
                let anchor = prefix.utf16.count
                var block = PromptBlock(text: full)
                block.revise(NSRange(location: 0, length: full.utf16.count), to: kept)
                XCTAssertEqual(block.text, kept)
                XCTAssertEqual(block.marks, [.init(range: .init(location: anchor, length: 0), removed: deleted)])
                var inserted = PromptBlock(text: kept)
                inserted.revise(NSRange(location: 0, length: kept.utf16.count), to: full)
                XCTAssertEqual(inserted.text, full)
                XCTAssertEqual(inserted.marks, [.init(range: .init(location: anchor, length: deleted.utf16.count))])
            }
        }
    }

    func testMixedRevisionKeepsWholeLinesAndLocalGraphemesInsideSelection() {
        let prefix = "🌿{{项目}}\n"
        let before = "  相同开头甲\n  相同开头乙\n今天☀️\n明天🍎\n保留"
        let after = "  相同开头乙\n今天🌦️\n明天🍏\n保留"
        var block = PromptBlock(text: prefix + before + "\n⟦图:A⟧")
        block.revise(.init(location: prefix.utf16.count, length: before.utf16.count), to: after)
        XCTAssertEqual(block.text, prefix + after + "\n⟦图:A⟧")
        XCTAssertEqual(block.marks?.compactMap(\.removed), ["  相同开头甲\n", "☀️", "🍎"])
        XCTAssertEqual(block.marks?.filter { $0.removed == nil }.map { (block.text as NSString).substring(with: $0.range) },
                       ["🌦️", "🍏"])
        XCTAssertEqual(block.marks?.first?.range.location, prefix.utf16.count)
        let layout = PromptComposition([block])
        let display = PromptDisplay(layout, show: true)
        XCTAssertEqual(display.rawRange(display.displayRange(layout.full)), layout.full)
    }

    func testRenumberingPreservesWholeItemsAndSeparatesBothNumbers() {
        let initial = "1. 写日记\n2. 做备份\n3. 多端同步\n4. 按日期搜索"
        let first = "1. 做备份\n2. 多端同步\n3. 按日期搜索"
        for (before, after, deleted, added) in [
            (initial, first, ["1. 写日记\n", "2", "3", "4"], ["1", "2", "3"]),
            (first, initial, ["1", "2", "3"], ["1. 写日记\n", "2", "3", "4"]),
            (initial, "1. 写日记\n2. 多端同步\n3. 按日期搜索", ["2. 做备份\n", "3", "4"], ["2", "3"]),
            (initial, "1. 多端同步\n2. 按日期搜索", ["1. 写日记\n2. 做备份\n", "3", "4"], ["1", "2"]),
            (initial, "2. 做备份\n3. 多端同步\n4. 按日期搜索", ["1. 写日记\n"], []),
            ("1. 甲\n\n2. 乙\n\n3. 丙", "1. 乙\n\n2. 丙", ["1. 甲\n\n", "2", "3"], ["1", "2"]),
            ("1. 甲\n2. 乙\n3. 丙", "1. 乙\n2. 丙丁", ["1. 甲\n", "2", "3"], ["1", "2", "丁"]),
            ("1. 写日记\n2. 做备份\n3. 同步", "1. 做备份和优化\n2. 同步",
             ["1. 写日记\n", "2", "3"], ["1", "和优化", "2"]),
            ("  9. 拍照\r\n  10. 备份\r\n  11. 录音", "  9. 备份\r\n  10. 录音",
             ["  9. 拍照\r\n", "10", "11"], ["9", "10"]),
            ("1、甲\n2、乙\n3、丙", "1、甲\n2、丙", ["2、乙\n", "3"], ["2"])
        ] {
            let prefix = "记录 🌳\n"
            var block = PromptBlock(text: prefix + before)
            block.revise(.init(location: prefix.utf16.count, length: before.utf16.count), to: after)
            XCTAssertEqual(block.text, prefix + after)
            let marks = block.marks ?? []
            XCTAssertEqual(marks.compactMap(\.removed), deleted)
            XCTAssertEqual(marks.filter { $0.removed == nil }.map { (block.text as NSString).substring(with: $0.range) }, added)
            let undo = NSMutableString(string: block.text)
            for mark in marks.reversed() { undo.replaceCharacters(in: mark.range, with: mark.removed ?? "") }
            XCTAssertEqual(undo as String, prefix + before)
        }
    }

    func testManualChangesDiscardOnlyTheReplacedMarks() {
        var block = PromptBlock(text: "甲原话乙旧词丙")
        block.revise(.init(location: 0, length: block.text.utf16.count), to: "甲新文乙新句丙")
        block.replace(.init(location: 1, length: 2), with: "定稿", ai: false)
        XCTAssertEqual(block.text, "甲定稿乙新句丙")
        XCTAssertEqual(block.marks, [.init(range: .init(location: 4, length: 0), removed: "旧词"),
                                     .init(range: .init(location: 4, length: 2))])
        block.replace(.init(location: 0, length: block.text.utf16.count), with: "", ai: false)
        XCTAssertNil(block.marks)
        block.replace(.init(), with: "重新开始", ai: false)
        XCTAssertEqual(block.text, "重新开始")
        XCTAssertNil(block.marks)
    }

    func testLoadRealignsEquivalentLegacyLineEditsOnly() throws {
        let store = PromptStore(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        var doc = PromptDocument()
        doc.draft = [
            .init(text: "- 乙", marks: [.init(range: .init(location: 2, length: 0), removed: "甲\n- ")]),
            .init(text: "- 甲\n- 乙", marks: [.init(range: .init(location: 2, length: 4))]),
            .init(text: "- 乙", marks: [.init(range: .init(location: 2, length: 0), removed: "甲\n+ ")])
        ]
        try store.save(doc)
        let loaded = try store.load()
        XCTAssertEqual(loaded.composition.raw, doc.composition.raw)
        XCTAssertEqual(loaded.draft[0].marks, [.init(range: .init(location: 0, length: 0), removed: "- 甲\n")])
        XCTAssertEqual(loaded.draft[1].marks, [.init(range: .init(location: 0, length: 4))])
        XCTAssertEqual(loaded.draft[2], doc.draft[2])
        try store.save(loaded)
        XCTAssertEqual(try store.load().draft, loaded.draft)
    }

    func testMovedBlankLineKeepsTheUnchangedParagraph() {
        var block = PromptBlock(text: "甲\n乙\n\n丙")
        block.revise(.init(location: 0, length: block.text.utf16.count), to: "甲\n\n乙\n丙")
        XCTAssertEqual(block.marks, [.init(range: .init(location: 2, length: 1)),
                                     .init(range: .init(location: 5, length: 0), removed: "\n")])
    }

    func testWholeItemAndAdjacentWordChangeStaySeparateInBothDirections() {
        let original = "- 甲\n- 乙\n- 丙", revised = "- 新乙\n- 丙"
        var block = PromptBlock(text: original)
        block.revise(.init(location: 0, length: original.utf16.count), to: revised)
        XCTAssertEqual(block.marks, [.init(range: .init(location: 0, length: 0), removed: "- 甲\n"),
                                     .init(range: .init(location: 2, length: 1))])
        var reverse = PromptBlock(text: revised)
        reverse.revise(.init(location: 0, length: revised.utf16.count), to: original)
        XCTAssertEqual(reverse.marks, [.init(range: .init(location: 0, length: 4)),
                                       .init(range: .init(location: 6, length: 0), removed: "新")])
        var selected = PromptBlock(text: original)
        selected.revise(.init(location: 2, length: 4), to: "")
        XCTAssertEqual(selected.marks, [.init(range: .init(location: 2, length: 0), removed: "甲\n- ")])
    }

    func testLargeRevisionKeepsAnchorsAndWholeAttachments() {
        let prefix = "前言\n", suffix = "\n末尾"
        let a = String(repeating: "甲", count: 2500), b = String(repeating: "乙", count: 2500)
        let old = prefix + a + "\n{{旧字段}}⟦图:A⟧" + suffix
        let new = prefix + b + "\n{{新字段}}⟦图:A⟧" + suffix
        var block = PromptBlock(text: old)
        block.revise(.init(location: 0, length: old.utf16.count), to: new)
        XCTAssertEqual(block.text, new)
        XCTAssertEqual(block.marks?.compactMap(\.removed), [a, "旧"])
        let additions = block.marks?.filter { $0.removed == nil }.map { (new as NSString).substring(with: $0.range) }
        XCTAssertEqual(additions, [b, "新"])
    }

    func testOlderDocumentLoadsAndRoundTrips() throws {
        var old = PromptDocument()
        old.draft = [.init(text: "甲"), .init(text: "乙")]
        let encoded = try JSONEncoder().encode(old)
        let str = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(str.contains("inline"))
        var doc = try JSONDecoder().decode(PromptDocument.self, from: encoded)
        try doc.validate()
        XCTAssertEqual(doc.composition.raw, "甲\n乙")
        doc.type("", in: .init(location: 1, length: 1))
        XCTAssertEqual(doc.composition.raw, "甲乙")
        doc.pictures = ["⟦图:A⟧": "/a/b.png"]
        let next = try JSONDecoder().decode(PromptDocument.self, from: JSONEncoder().encode(doc))
        XCTAssertEqual(next.composition.raw, "甲乙")
        XCTAssertEqual(next.pictures, doc.pictures)
    }

    @MainActor func testCopySelectionGoalLiteralBracesAndUndo() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        owner.type("中文🍏{{项目}}", range: NSRange())
        owner.select(.init(location: 0, length: 4))
        XCTAssertTrue(owner.copyDraft(to: board))
        XCTAssertEqual(board.string(forType: .string), "中文🍏")
        owner.select(.init(location: 4, length: 0))
        XCTAssertTrue(owner.copyDraft(to: board))
        owner.toggleGoal()
        XCTAssertTrue(owner.copyDraft(to: board))
        XCTAssertEqual(board.string(forType: .string), "/goal 中文🍏{{项目}}")
        owner.toggleGoal()
        XCTAssertEqual(owner.document.composition.raw, "中文🍏{{项目}}")
        owner.undoDraft()
        XCTAssertTrue(owner.goal)
        owner.redoDraft()
        XCTAssertFalse(owner.goal)
        let before = owner.document.draft
        owner.change(.ai(UUID())) { $0.draft[0].revise(.init(location: 0, length: 2), to: "说明") }
        XCTAssertTrue(owner.history.canUndoAI)
        owner.undoDraft()
        XCTAssertEqual(owner.document.draft, before)
        owner.redoDraft()
        XCTAssertTrue(owner.document.composition.raw.contains("说明"))
    }

    @MainActor func testDraftSpacingAndParagraphRailsSurviveReflow() throws {
        _ = NSApplication.shared
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        let text = "- 第一项\n- " + String(repeating: "很长的内容", count: 6) + "\n\n \t\n最后一段"
        var block = PromptBlock(text: "")
        block.revise(.init(), to: text)
        owner.document.draft = [block]
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 420))
        let view = PromptTextView(frame: scroll.bounds)
        view.configure(owner)
        scroll.documentView = view
        XCTAssertNil(view.textLayoutManager)
        let manager = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        var priorHeight: CGFloat = 0
        for width in [360, 190] {
            scroll.setFrameSize(NSSize(width: width, height: 420))
            scroll.layoutSubtreeIfNeeded()
            manager.ensureLayout(for: container)
            var origins: [CGFloat] = []
            manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { rect, _, _, _, _ in
                origins.append(rect.minY)
            }
            guard origins.count > 5 else { return XCTFail("Expected a wrapped line") }
            let step = origins[1] - origins[0]
            for (a, b) in zip(origins, origins.dropFirst()) { XCTAssertEqual(b - a, step, accuracy: 0.5) }
            let rects = view.changeRects()
            XCTAssertTrue(rects.inline.isEmpty)
            XCTAssertEqual(rects.added.count, 1)
            let first = try XCTUnwrap(rects.added.first)
            XCTAssertEqual(first.width, 2.5)
            XCTAssertEqual(first.minY, view.textContainerOrigin.y, accuracy: 0.01)
            XCTAssertEqual(first.height, step * CGFloat(origins.count), accuracy: 0.01)
            XCTAssertEqual(first.minY + manager.location(forGlyphAt: 0).y, 28, accuracy: 0.5)
            XCTAssertLessThan(first.maxX, view.textContainerOrigin.x)
            XCTAssertGreaterThan(first.height, priorHeight)
            priorHeight = first.height
            XCTAssertGreaterThan(first.maxY, try XCTUnwrap(origins.last) + view.textContainerOrigin.y)
            XCTAssertEqual(view.string, text)
        }
        owner.showMarks = false
        view.sync()
        XCTAssertTrue(view.changeRects().added.isEmpty)
        XCTAssertEqual(view.string, text)
    }

    @MainActor func testCaretLineFragmentsMatchRailsAndKeepAttachmentHeights() throws {
        _ = NSApplication.shared
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 300))
        view.configure(owner)
        let manager = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        let ordinary = manager.defaultLineHeight(for: .systemFont(ofSize: 16)) + 7
        for text in ["正文\n\n有⟦图:ABC⟧的行\n末行", "正文\n\n有⟦图:ABC⟧的行\n末行\n"] {
            var block = PromptBlock(text: "")
            block.revise(.init(), to: text)
            owner.document.draft = [block]
            view.sync()
            manager.ensureLayout(for: container)
            var rects: [NSRect] = []
            manager.enumerateLineFragments(forGlyphRange: .init(location: 0, length: manager.numberOfGlyphs)) { line, used, _, _, _ in
                XCTAssertEqual(line.height, used.height)
                rects.append(line)
            }
            XCTAssertEqual(rects.map(\.height), [ordinary, ordinary, 30, ordinary])
            for (a, b) in zip(rects, rects.dropFirst()) { XCTAssertEqual(a.maxY, b.minY, accuracy: 0.01) }
            let rails = view.changeRects().added
            XCTAssertEqual(rails.count, 1)
            XCTAssertEqual(rails.first?.height, rects.reduce(0) { $0 + $1.height })
            if text.hasSuffix("\n") { XCTAssertEqual(manager.extraLineFragmentRect.height, ordinary) }
        }
    }

    @MainActor func testBlankLineRailsUseEditedTerminatorsAndRespectOriginalGaps() throws {
        _ = NSApplication.shared
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 420))
        view.configure(owner)
        func show(_ before: String, _ after: String) {
            var block = PromptBlock(text: before)
            block.revise(.init(location: 0, length: before.utf16.count), to: after)
            owner.document.draft = [block]
            owner.showMarks = true
            view.sync()
        }
        for newline in ["\n", "\r\n"] {
            let original = "甲" + newline + "乙"
            for gap in [newline, " \t" + newline, newline + newline] {
                let separated = "甲" + newline + gap + "乙"
                show(original, separated)
                let inserted = view.changeRects()
                XCTAssertEqual(inserted.added.count, 1)
                XCTAssertTrue(inserted.removed.isEmpty && inserted.inline.isEmpty)
                let green = try XCTUnwrap(inserted.added.first)
                XCTAssertEqual(green.width, 2.5)
                XCTAssertGreaterThan(green.minY, view.textContainerOrigin.y)
                XCTAssertEqual(green.height > 30, gap == newline + newline)
                show(separated, original)
                XCTAssertEqual(view.string, separated)
                XCTAssertEqual(view.changeRects().removed, [green])
                XCTAssertTrue(view.changeRects().added.isEmpty && view.changeRects().inline.isEmpty)
                XCTAssertEqual(owner.document.composition.raw, original)
                owner.showMarks = false
                view.sync()
                XCTAssertEqual(view.string, original)
                XCTAssertTrue(view.changeRects().removed.isEmpty)
            }
        }
        show("甲\n\n乙", "甲\n新增一\n\n新增二\n乙")
        XCTAssertEqual(view.changeRects().added.count, 2)
        show("甲", "甲\n")
        XCTAssertTrue(view.changeRects().added.isEmpty)
        show("甲", "甲\n\n")
        XCTAssertEqual(view.changeRects().added.count, 1)
        show("甲\n\n", "甲")
        XCTAssertEqual(view.changeRects().removed.count, 1)
    }

    @MainActor func testStrikethroughAndCaretStayOnTheirOwnListItems() throws {
        _ = NSApplication.shared
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let header = "已确定：\n\n", deleted = "- 自用工具。\n", kept = "- 在浏览器里打开。"
        owner.type(header + deleted + kept, range: .init())
        let scope = try PromptScope(owner.document, selection: .init(), preset: .custom, instruction: "删掉第一项")
        XCTAssertTrue(try owner.applyAgentResult(scope.applying(.init(text: header + kept)), turnID: UUID()))
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 200))
        view.configure(owner)
        XCTAssertEqual(view.string, header + deleted + kept)
        let storage = try XCTUnwrap(view.textStorage)
        let start = header.utf16.count, end = start + deleted.utf16.count
        for i in start..<(end - 1) {
            XCTAssertNotNil(storage.attribute(.strikethroughStyle, at: i, effectiveRange: nil))
        }
        XCTAssertNil(storage.attribute(.strikethroughStyle, at: end, effectiveRange: nil))
        XCTAssertTrue(view.changeRects().removed.isEmpty)
        XCTAssertEqual(view.selectedRange().location, end)
        XCTAssertEqual(owner.selection.location, start)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(owner.copyDraft(to: board))
        XCTAssertEqual(board.string(forType: .string), header + kept)
        owner.showMarks = false
        view.sync()
        XCTAssertEqual(view.selectedRange().location, start)
        XCTAssertEqual(view.string, header + kept)
        owner.undoDraft()
        XCTAssertEqual(owner.document.composition.raw, header + deleted + kept)
        owner.redoDraft()
        XCTAssertEqual(owner.document.composition.raw, header + kept)
    }

    @MainActor func testInlineMarksRespectAttachmentsDeletionsAndMatching() throws {
        _ = NSApplication.shared
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        let raw = "保留{{城市}}新词⟦图:A⟧。\n整段{{字段}}"
        let added = (raw as NSString).range(of: "新词")
        let last = (raw as NSString).range(of: "整段{{字段}}")
        owner.document.draft = [PromptBlock(text: raw, marks: [
            .init(range: NSRange(location: added.location, length: 0), removed: "旧词"),
            .init(range: added), .init(range: last)
        ])]
        let match = PromptMatch(source: UUID(), name: "匹配", range: added, partial: false, sourceIndex: 0)
        owner.matchesInDraft = [match]
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 440, height: 200))
        let view = PromptTextView(frame: scroll.bounds)
        view.configure(owner)
        scroll.documentView = view
        let storage = try XCTUnwrap(view.textStorage)
        XCTAssertEqual(view.string, "保留{{城市}}旧词新词\u{fffc}。\n整段{{字段}}")
        let old = storage.attributes(at: added.location, effectiveRange: nil)
        XCTAssertEqual(old[.foregroundColor] as? NSColor, PromptInk.removal)
        XCTAssertEqual(old[.strikethroughStyle] as? Int, NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(old[.strikethroughColor] as? NSColor, PromptInk.strike)
        XCTAssertNil(old[.backgroundColor])
        XCTAssertEqual(storage.attribute(.foregroundColor, at: added.location + 2, effectiveRange: nil) as? NSColor, PromptInk.addition)
        XCTAssertEqual(view.changeRects().added.count, 1)
        let highlights = view.changeRects().inline
        XCTAssertEqual(highlights.count, 1)
        let manager = try XCTUnwrap(view.layoutManager)
        let range = manager.glyphRange(forCharacterRange: NSRange(location: added.location + 2, length: 2), actualCharacterRange: nil)
        let bounds = manager.boundingRect(forGlyphRange: range, in: try XCTUnwrap(view.textContainer))
        let tint = try XCTUnwrap(highlights.first)
        XCTAssertEqual(tint.minX, bounds.minX + view.textContainerOrigin.x, accuracy: 0.5)
        XCTAssertEqual(tint.width, bounds.width, accuracy: 0.5)
        XCTAssertLessThan(tint.height, bounds.height)
        XCTAssertNil(view.draftTarget(at: added.location))
        XCTAssertEqual(view.draftTarget(at: added.location + 2), .match(match.id))
        owner.hoveredTarget = .match(match.id)
        view.sync()
        XCTAssertEqual(storage.attribute(.underlineStyle, at: added.location + 2, effectiveRange: nil) as? Int, NSUnderlineStyle.thick.rawValue)
        XCTAssertEqual(view.changeRects().inline, highlights)
        owner.showMarks = false
        view.sync()
        XCTAssertEqual(view.string, "保留{{城市}}新词\u{fffc}。\n整段{{字段}}")
        XCTAssertTrue(view.changeRects().inline.isEmpty)
        XCTAssertEqual(owner.document.composition.raw, raw)
    }

    @MainActor func testDraftInputMethodCommitsOnlyFinalTextAndUpdatesRail() throws {
        _ = NSApplication.shared
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let original = "新增段落\n\n输入内容"
        var block = PromptBlock(text: "")
        block.revise(.init(), to: original)
        owner.change(.ai(UUID())) { $0.draft = [block] }
        owner.select(NSRange(location: original.utf16.count, length: 0))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let view = PromptTextView(frame: scroll.bounds)
        view.configure(owner)
        scroll.documentView = view
        XCTAssertEqual(view.changeRects().added.count, 1)
        let fullHeight = try XCTUnwrap(view.changeRects().added.first).height
        view.setMarkedText("pin", selectedRange: .init(location: 3, length: 0), replacementRange: view.selectedRange())
        view.sync()
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(owner.document.composition.raw, original)
        view.setMarkedText("拼音", selectedRange: .init(location: 2, length: 0), replacementRange: view.markedRange())
        view.unmarkText()
        XCTAssertEqual(owner.document.composition.raw, original + "拼音")
        XCTAssertEqual(view.changeRects().added.count, 1)
        XCTAssertLessThan(try XCTUnwrap(view.changeRects().added.first).height, fullHeight)
        XCTAssertEqual(view.changeRects().inline.count, 1)
        owner.undoDraft()
        view.sync()
        XCTAssertEqual(view.changeRects().added.first?.height, fullHeight)
        owner.redoDraft()
        view.sync()
        XCTAssertEqual(view.string, original + "拼音")
        XCTAssertEqual(view.changeRects().added.count, 1)
    }

    @MainActor func testReplacingVisibleDeletionsUsesOriginalInputRange() throws {
        _ = NSApplication.shared
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 190))
        view.configure(owner)
        var block = PromptBlock(text: "旧文")
        block.revise(.init(location: 0, length: 2), to: "新文")
        for (replacement, composing) in [("旧稿", false), ("旧稿", true), ("旧新文", false)] {
            owner.change(.ai(UUID())) { $0.draft = [block] }
            owner.showMarks = true
            view.sync()
            XCTAssertEqual(view.string, "旧新文")
            view.selectAll(nil)
            if composing {
                view.setMarkedText("jiugao", selectedRange: .init(location: 6, length: 0), replacementRange: view.selectedRange())
                XCTAssertEqual(owner.document.composition.raw, "新文")
                view.insertText(replacement, replacementRange: view.markedRange())
            } else {
                view.insertText(replacement, replacementRange: .init(location: NSNotFound, length: 0))
            }
            XCTAssertEqual(owner.document.composition.raw, replacement)
            XCTAssertNil(owner.document.draft.first?.marks)
            XCTAssertTrue(owner.copyDraft(to: board))
            XCTAssertEqual(board.string(forType: .string), replacement)
            let next = try PromptScope(owner.document, selection: .init(), preset: .custom, instruction: "继续")
            XCTAssertEqual(next.text, replacement)
            owner.undoDraft()
            XCTAssertEqual(owner.document.draft, [block])
            owner.redoDraft()
            XCTAssertEqual(owner.document.composition.raw, replacement)
        }
        owner.change(.ai(UUID())) { $0.draft = [block] }
        view.sync()
        view.selectAll(nil)
        view.deleteBackward(nil)
        XCTAssertTrue(owner.document.draft.isEmpty)
        view.insertText("新稿", replacementRange: view.selectedRange())
        XCTAssertEqual(view.string, "新稿")
    }

    @MainActor func testShiftArrowsCrossDeletedTextAndSelectWholeLiveUnits() throws {
        _ = NSApplication.shared
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 190))
        view.configure(owner)
        let left = "👩🏾‍💻", right = "⟦图:ABC⟧"
        let middle = left.utf16.count
        owner.document.draft = [.init(text: left + right, marks: [
            .init(range: .init(location: middle, length: 0), removed: "已删除的内容")
        ])]
        owner.select(.init(location: middle, length: 0))
        view.sync()
        view.moveLeftAndModifySelection(nil)
        view.sync()
        XCTAssertEqual(owner.selection, NSRange(location: 0, length: middle))
        view.moveRightAndModifySelection(nil)
        XCTAssertEqual(owner.selection, NSRange(location: middle, length: 0))
        view.moveRightAndModifySelection(nil)
        XCTAssertEqual(owner.selection, NSRange(location: middle, length: right.utf16.count))
        view.moveLeftAndModifySelection(nil)
        XCTAssertEqual(owner.selection, NSRange(location: middle, length: 0))
        owner.select(.init())
        view.sync()
        for _ in 0..<2 {
            view.moveRightAndModifySelection(nil)
            view.sync()
        }
        XCTAssertEqual(owner.selection, owner.document.composition.full)
    }

    @MainActor func testLongRemovalRevealsItsBeginningWithoutMovingCaretIntoIt() throws {
        _ = NSApplication.shared
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 150))
        let view = PromptTextView(frame: scroll.bounds)
        view.configure(owner)
        scroll.documentView = view
        let heading = String(repeating: "保留上文\n", count: 15)
        let removed = String(repeating: "被删除的行\n", count: 50)
        let tail = "保留末行"
        owner.type(heading + removed + tail, range: .init())
        view.sync()
        let scope = try PromptScope(owner.document, selection: .init(), preset: .custom, instruction: "删除中间部分")
        XCTAssertTrue(try owner.applyAgentResult(scope.applying(.init(text: heading + tail)), turnID: UUID()))
        view.sync()
        let manager = try XCTUnwrap(view.layoutManager)
        let glyph = manager.glyphIndexForCharacter(at: heading.utf16.count)
        let y = manager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).midY + view.textContainerOrigin.y
        XCTAssertTrue((view.visibleRect.minY...view.visibleRect.maxY).contains(y))
        XCTAssertEqual(view.selectedRange().location, (heading + removed).utf16.count)
        XCTAssertEqual(owner.selection.location, heading.utf16.count)
    }

    @MainActor func testNativeEditorTypingAndPicturePaths() throws {
        _ = NSApplication.shared
        let folder = try temporaryDirectory()
        let owner = PromptController(url: AppDataFile.prompts.url(in: folder))
        owner.restore()
        defer { owner.stop() }
        let editor = PromptTextView(frame: .init(x: 0, y: 0, width: 450, height: 200))
        editor.configure(owner)
        editor.insertText("图在这里", replacementRange: .init(location: 0, length: 0))
        XCTAssertEqual(owner.document.composition.raw, "图在这里")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = try XCTUnwrap(NSImage(systemSymbolName: "calendar", accessibilityDescription: nil))
        let data = try XCTUnwrap(image.tiffRepresentation)
        let url = folder.appendingPathComponent("中文 空格.tiff")
        try data.write(to: url)
        board.writeObjects([url as NSURL])
        XCTAssertTrue(editor.receive(board, at: 1))
        XCTAssertEqual(editor.string, "图\u{fffc}在这里")
        XCTAssertTrue(owner.copyDraft(to: board))
        XCTAssertEqual(board.string(forType: .string), "图\(url.path)在这里")
        owner.undoDraft()
        editor.sync()
        XCTAssertEqual(editor.string, "图在这里")
        board.clearContents()
        board.setData(data, forType: .tiff)
        XCTAssertTrue(editor.receive(board, at: 2))
        let pasted = try XCTUnwrap(owner.document.pictures?.values.first)
        XCTAssertTrue(pasted.contains("PromptImages"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pasted))
        try FileManager.default.removeItem(atPath: pasted)
        XCTAssertFalse(owner.copyDraft(to: board))
    }

    func testRelevanceAndManualMultiTermSearch() {
        var doc = PromptDocument()
        doc.entries = [
            .init(title: "其他", blocks: [.init(text: "请审核所有清单")]),
            .init(title: "清单", blocks: [.init(text: "整理内容")]),
            .init(title: "图片预览", blocks: [.init(text: "缩略图")])
        ]
        XCTAssertEqual(doc.matches(search: "清单", filter: []).first?.title, "清单")
        XCTAssertEqual(doc.matches(search: "清单 审核", filter: []).map(\.title), ["其他"])
        XCTAssertEqual(doc.matches(search: "预览图", filter: []).first?.title, "图片预览")
        XCTAssertTrue(doc.matches(search: "无关", filter: []).isEmpty)
    }
}
