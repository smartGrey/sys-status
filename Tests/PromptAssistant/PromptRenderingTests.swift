import AppKit
import XCTest
@testable import StatusBarCore

@MainActor
final class PromptRenderingTests: XCTestCase {
    private let source = PromptEntry(title: "场景", blocks: [.init(text: "周报")])

    func testPreviewSharesBodyAndStartsBelowRoot() throws {
        let child = PromptEntry(title: "示例", blocks: [.init(text: "以"), .init(source: source.id, inline: true)])
        let root = PromptEntry(title: "写法", blocks: [.init(text: "# 标题\n"), .init(source: child.id),
                                                   .init(text: "⟦图:ABC⟧", inline: true)])
        let graph = PromptLibrary([source, child, root])
        let body = PromptPreviewBody(root, library: graph)
        let preview = PromptPreviewView(content: body, pictures: nil, width: 300, height: 300)
        XCTAssertFalse(preview.acceptsFirstResponder)
        XCTAssertFalse(preview.clipped)
        XCTAssertEqual(body.layout.raw, graph.bodies[root.id])
        XCTAssertEqual(preview.manager.references.map(\.ref.path), [["示例"], ["示例", "场景"]])
        let text = preview.storage
        let titleFont = try XCTUnwrap(text.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)
        XCTAssertGreaterThan(titleFont.pointSize, PromptBodyRenderer.size)
        for run in preview.manager.references {
            let start = run.range.location
            XCTAssertTrue(text.attribute(.attachment, at: start, effectiveRange: nil) is NSTextAttachment)
            XCTAssertEqual(text.attribute(.toolTip, at: start, effectiveRange: nil) as? String, run.ref.path.joined(separator: " › "))
        }
        let missing = try XCTUnwrap(text.attribute(.attachment, at: text.length - 1, effectiveRange: nil) as? NSTextAttachment)
        XCTAssertNotNil(missing.image)
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        owner.document = PromptDocument(entries: [source, child, root], draft: root.blocks)
        let editor = PromptTextView(frame: NSRect(x: 0, y: 0, width: 334, height: 300))
        editor.configure(owner)
        XCTAssertEqual(editor.string, text.string)
        let manager = try XCTUnwrap(editor.layoutManager as? PromptLayoutManager)
        XCTAssertEqual(manager.references.map(\.range), preview.manager.references.map(\.range))
        XCTAssertTrue(owner.textView === editor)
    }

    func testSharedEndpointsAdjacentOccurrencesAndDeletedText() {
        let child = PromptEntry(title: "子", blocks: [.init(text: "⟦图:AB⟧好")])
        let parent = PromptEntry(title: "父", blocks: [.init(source: child.id)])
        let body = PromptComposition([
            .init(text: "前", marks: [.init(range: NSRange(), removed: "原文")]),
            .init(source: parent.id, inline: true), .init(source: parent.id, inline: true)
        ], library: PromptLibrary([child, parent]))
        let display = PromptDisplay(body, show: true)
        let runs = display.referenceRuns
        XCTAssertEqual(runs.map(\.ref.source), [parent.id, child.id, parent.id, child.id])
        XCTAssertEqual(runs.map(\.range), [
            NSRange(location: 3, length: 4), NSRange(location: 4, length: 3),
            NSRange(location: 7, length: 4), NSRange(location: 8, length: 3)
        ])
        XCTAssertEqual(display.rawRange(runs[0].range), runs[0].ref.range)
    }

    func testMatchAcrossLinkUnderlinesOnlyOrdinaryText() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        owner.document = PromptDocument(entries: [source], draft: [
            .init(text: "请写"), .init(source: source.id, inline: true), .init(text: "。", inline: true)
        ])
        let hit = PromptMatch(source: UUID(), name: "整句", range: owner.composition.full, partial: false, sourceIndex: 0)
        owner.matchesInDraft = [hit]
        owner.hoveredTarget = .match(hit.id)
        let editor = PromptTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        editor.configure(owner)
        let manager = try XCTUnwrap(editor.layoutManager as? PromptLayoutManager)
        let run = try XCTUnwrap(manager.references.first)
        XCTAssertEqual(manager.matched, [run.range])
        let text = try XCTUnwrap(editor.textStorage)
        for offset in 0..<text.length {
            let marked = text.attribute(.underlineStyle, at: offset, effectiveRange: nil) != nil
            XCTAssertEqual(marked, !NSLocationInRange(offset, run.range))
        }
        XCTAssertEqual(owner.composition.raw, "请写周报。")
        owner.hoveredTarget = nil
        editor.sync()
        XCTAssertTrue(manager.matched.isEmpty)
    }

    func testPreviewTruncatesAtLineAndCharacterBoundaries() throws {
        let prefix = String(repeating: "字", count: 4095)
        let child = PromptEntry(title: "长文", blocks: [.init(text: prefix + "👩🏽‍💻后文")])
        let item = PromptEntry(title: "父", blocks: [.init(source: child.id), .init(source: source.id)])
        let body = PromptPreviewBody(item, library: PromptLibrary([child, item, source]))
        XCTAssertTrue(body.truncated)
        XCTAssertEqual(body.layout.raw, prefix)
        XCTAssertEqual(body.layout.references.map(\.range), [body.layout.full])
        let preview = PromptPreviewView(content: body, pictures: nil, width: 240, height: 130)
        XCTAssertTrue(preview.clipped)
        XCTAssertLessThanOrEqual(preview.intrinsicContentSize.height, 130)
        let last = preview.visibleGlyphs.length - 1
        XCTAssertGreaterThan(last, 0)
        var line = NSRange()
        _ = preview.manager.lineFragmentRect(forGlyphAt: last, effectiveRange: &line)
        XCTAssertEqual(NSMaxRange(line), last + 1)
    }

    func testContinuousParagraphAndTwoPartialRowsAvoidUnrelatedText() throws {
        let paragraph = PromptReferenceShape(rows: [
            CGRect(x: 5, y: 0, width: 100, height: 32),
            CGRect(x: 5, y: 32, width: 0, height: 25),
            CGRect(x: 5, y: 57, width: 50, height: 30)
        ], standalone: true, depth: 0)
        XCTAssertTrue(paragraph.path.contains(CGPoint(x: 98, y: 40)))
        XCTAssertFalse(paragraph.path.contains(CGPoint(x: 5.2, y: 0.2)))
        let inline = PromptReferenceShape(rows: [
            CGRect(x: 100, y: 0, width: 90, height: 32),
            CGRect(x: 0, y: 32, width: 60, height: 25)
        ], standalone: false, depth: 1)
        // Sample the actual fill and stroke, including the implicit closing
        // edges between lines, which are not part of the stroked path.
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 200, height: 60, bitsPerComponent: 8,
                                             bytesPerRow: 800, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.clear(CGRect(x: 0, y: 0, width: 200, height: 60))
        inline.paint(in: bitmap, nested: true, active: true)
        let data = try XCTUnwrap(bitmap.data?.assumingMemoryBound(to: UInt8.self))
        func alpha(_ x: Int, _ y: Int) -> UInt8 { data[(59 - y) * 800 + x * 4 + 3] }
        XCTAssertGreaterThan(alpha(160, 20), 0)
        XCTAssertGreaterThan(alpha(20, 45), 0)
        XCTAssertEqual(alpha(160, 45), 0)
        XCTAssertEqual(alpha(20, 20), 0)
        XCTAssertEqual(alpha(100, 2), 0)
        XCTAssertEqual(alpha(59, 54), 0)
        XCTAssertEqual(alpha(189, 20), alpha(160, 20))
    }
}
