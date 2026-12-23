import AppKit
import XCTest
@testable import StatusBarCore

@MainActor
final class PromptRemovalTests: XCTestCase {
    private let source = PromptEntry(title: "原句", blocks: [.init(text: "一段正文")], allowsAIReference: false)

    private func controller() throws -> PromptController {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        owner.document = PromptDocument(enabled: true, entries: [source])
        return owner
    }

    func testTwoDistinctSheetsAndCancellation() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a macOS display") }
        let owner = try controller()
        defer { owner.stop() }
        let parents = (1...50).map { PromptEntry(title: "第\($0)条很长的引用提示词", blocks: [.init(source: source.id)]) }
        owner.document.entries += parents
        let panel = try XCTUnwrap(owner.panelContent.show(.zero, screen, false))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.makeKeyAndOrderFront(nil)
        try await waitUntil { owner.textView?.window === panel }
        owner.requestRemoval(source.id)
        try await waitUntil { panel.attachedSheet != nil }
        let first = try XCTUnwrap(panel.attachedSheet)
        XCTAssertLessThanOrEqual(first.frame.height, 450)
        XCTAssertGreaterThanOrEqual(first.frame.width, 450)
        owner.continueRemoval()
        XCTAssertTrue(owner.presentingDialog)
        try await waitUntil(timeout: .seconds(4)) {
            guard case .confirmRemoval = owner.dialog else { return false }
            return panel.attachedSheet != nil && panel.attachedSheet !== first
        }
        XCTAssertFalse(first.isVisible)
        let final = try XCTUnwrap(panel.attachedSheet)
        try await waitUntil { final.isVisible }
        func press(_ key: String, code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                       timestamp: 0, windowNumber: final.windowNumber, context: nil,
                                                       characters: key, charactersIgnoringModifiers: key,
                                                       isARepeat: false, keyCode: code))
            if !final.performKeyEquivalent(with: event) { final.sendEvent(event) }
        }
        try press("\r", code: 36)
        XCTAssertTrue(owner.presentingDialog)
        try press("\u{1b}", code: 53)
        try await waitUntil { panel.attachedSheet == nil }
        XCTAssertFalse(owner.presentingDialog)
        XCTAssertEqual(owner.document.entries, [source] + parents)
    }

    func testReviewIncludesBothDraftPathsAndManualExposure() throws {
        let owner = try controller()
        defer { owner.stop() }
        let parent = PromptEntry(title: "直接", blocks: [.init(source: source.id)])
        let other = PromptEntry(title: "间接", blocks: [.init(source: parent.id)])
        owner.document.entries += [parent, other]
        owner.document.draft = [.init(source: source.id), .init(source: other.id)]
        let original = owner.composition.raw
        owner.requestRemoval(source.id)
        guard case .reviewRemoval(let review) = owner.dialog else { return XCTFail() }
        XCTAssertEqual(review.impact.direct, [parent])
        XCTAssertEqual(review.impact.indirect, [other])
        XCTAssertEqual(review.impact.via, [other])
        XCTAssertTrue(review.impact.draft)
        XCTAssertEqual(review.exposed, [parent.title])
        XCTAssertNotNil(review.warning)
        owner.confirmRemoval()
        XCTAssertEqual(owner.document.entries.first, source)
        owner.continueRemoval()
        owner.requestRemoval(other.id)
        XCTAssertNil(owner.dialog)
        owner.dialogDismissed()
        guard case .confirmRemoval(let final) = owner.dialog else { return XCTFail() }
        XCTAssertEqual(final, review)
        owner.confirmRemoval()
        owner.confirmRemoval()
        XCTAssertNil(owner.library.entries[source.id])
        XCTAssertEqual(owner.library.entries[parent.id]?.blocks.first?.text, "一段正文")
        XCTAssertEqual(owner.library.entries[other.id]?.sources, [parent.id])
        XCTAssertNil(owner.document.draft.first?.source)
        XCTAssertEqual(owner.document.draft.last?.source, other.id)
        XCTAssertEqual(owner.composition.raw, original)
    }

    func testUnreferencedRemovalAndChangedDependencies() throws {
        let owner = try controller()
        defer { owner.stop() }
        owner.requestRemoval(source.id)
        guard case .confirmRemoval(let plan) = owner.dialog else { return XCTFail() }
        XCTAssertFalse(plan.referenced)
        owner.document.draft = [.init(source: source.id)]
        owner.confirmRemoval()
        XCTAssertNotNil(owner.issue)
        XCTAssertEqual(owner.document.entries, [source])
        owner.requestRemoval(source.id)
        guard case .reviewRemoval = owner.dialog else { return XCTFail() }
        owner.dialog = nil
        owner.dialogDismissed()
        XCTAssertNil(owner.dialog)
        owner.document.draft = []
        owner.requestRemoval(source.id)
        owner.confirmRemoval()
        XCTAssertTrue(owner.document.entries.isEmpty)
    }

    func testFailedSavePreservesSourceAndReference() throws {
        let owner = try controller()
        defer { owner.stop() }
        owner.insert(source)
        XCTAssertTrue(owner.flush())
        owner.requestRemoval(source.id)
        owner.continueRemoval()
        owner.dialogDismissed()
        try Data("corrupt".utf8).write(to: owner.store.url)
        owner.confirmRemoval()
        XCTAssertTrue(owner.issue?.contains("删除失败") == true)
        XCTAssertEqual(owner.document.entries, [source])
        XCTAssertEqual(owner.document.draft.first?.source, source.id)
    }
}
