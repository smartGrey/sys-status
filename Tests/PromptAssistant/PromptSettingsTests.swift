import SwiftUI
import XCTest
@testable import StatusBarCore

final class PromptSettingsTests: XCTestCase {
    func testPresetsRoundTripWithoutChangingRequestProtocol() throws {
        XCTAssertEqual(PromptService.allCases, [
            .custom, .deepSeek, .miniMax, .kimi, .glm, .bailian, .ark, .siliconFlow, .openAI, .gemini, .openRouter
        ])
        XCTAssertEqual([.custom] + PromptService.domestic + PromptService.international, PromptService.allCases)
        XCTAssertEqual(PromptConnection.blank.service, .custom)
        for service in PromptService.allCases where service != .custom {
            let initial = PromptConnection.blank
            var next = initial.replacingAddress(service.address, preset: service)
            XCTAssertEqual(next.name, service.rawValue)
            XCTAssertEqual(next.service, service)
            XCTAssertEqual(next.id, initial.id)
            XCTAssertEqual(next.model, service == .deepSeek ? .flash : nil)
            let client = PromptAPIClient(connection: next)
            let list = try client.request("models", key: "dummy-token")
            XCTAssertEqual(list.httpMethod, "GET")
            XCTAssertEqual(list.url?.absoluteString, service.address + "/models")
            let request = try client.request("chat/completions", key: "dummy-token", body: Data())
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, service.address + "/chat/completions")
            next.address += "/chat/completions/"
            XCTAssertEqual(next.service, service)
        }
        XCTAssertEqual(PromptConnection(address: "https://api.deepseek.com/v1/").service, .deepSeek)
        XCTAssertEqual(PromptConnection(address: "https://example.com/v1").service, .custom)
    }

    func testExistingCustomConnectionsMatchNewPresetsWithoutLosingSettings() throws {
        let endpoints: [(PromptService, String)] = [
            (.miniMax, "https://api.minimax.cn/v1"),
            (.ark, "https://ark.cn-beijing.volces.com/api/v3"),
            (.siliconFlow, "https://api.siliconflow.cn/v1")
        ]
        for (service, address) in endpoints {
            let existing = PromptConnection(name: "工作账号", address: address + "/",
                models: [.init(id: "my-model")], selected: "my-model", credentialID: UUID(), keySuffix: "1234")
            let saved = try JSONDecoder().decode(PromptConnection.self, from: JSONEncoder().encode(existing))
            XCTAssertEqual(saved.service, service)
            XCTAssertEqual(saved, existing)
            XCTAssertTrue(saved.canReuseKey(from: existing))
            let changed = existing.replacingAddress(PromptService.openAI.address, preset: .openAI)
            XCTAssertFalse(changed.canReuseKey(from: existing))
            XCTAssertTrue(changed.models.isEmpty)
            XCTAssertEqual(changed.name, existing.name)
        }
    }

    func testChangingEndpointResetsModelsAndPreservesCustomName() {
        let current = PromptConnection(name: "我的连接", credentialID: UUID(), keySuffix: "0000")
        let same = current.replacingAddress(current.address + "/chat/completions/")
        XCTAssertEqual(same.models, current.models)
        XCTAssertEqual(same.keySuffix, current.keySuffix)
        XCTAssertTrue(same.canReuseKey(from: current))
        XCTAssertFalse(same.canReuseKey(from: PromptConnection()))
        let next = current.replacingAddress(PromptService.openAI.address, preset: .openAI)
        XCTAssertEqual(next.service, .openAI)
        XCTAssertEqual(next.name, current.name)
        XCTAssertTrue(next.models.isEmpty)
        XCTAssertTrue(next.selected.isEmpty)
        XCTAssertNil(next.keySuffix)
        XCTAssertFalse(next.canReuseKey(from: current))
        let custom = current.replacingAddress("https://example.com/v1")
        XCTAssertEqual(custom.service, .custom)
        XCTAssertNil(custom.model)
        XCTAssertFalse(custom.canReuseKey(from: current))
        XCTAssertEqual(custom.name, current.name)
        let unset = PromptConnection().replacingAddress("", preset: .custom)
        XCTAssertEqual(unset.name, "")
        XCTAssertNil(unset.baseURL)
    }

    @MainActor func testSummarySoftBreaksPreserveSourceAndShortWords() {
        let natural = ["短句", "中文标点，注意换行。尽量保留「完整的词语」及填空〔名称〕。", "请先检查 API 连接和 ID，不要改动其他内容。", "👩🏽‍💻🇨🇳👨‍👩‍👧‍👦e\u{301}"]
        for text in natural {
            XCTAssertEqual(PromptSummaryText.wrapped(text, width: 187), text)
        }
        let originals = [
            "请检查应用和系统的 AuthenticationManager 配置，确认使用了哪个网络地址。",
            "请检查应用和系统的 /Users/test/ProjectName/SomeLongFileName.swift 作为参考路径。",
            "https://example.com/abc/tooling/CopiedAssets/abcdefghijklmnop"
        ]
        for text in originals {
            let shown = PromptSummaryText.wrapped(text, width: 241)
            XCTAssertTrue(shown.contains("\u{200B}"), text)
            XCTAssertEqual(shown.replacingOccurrences(of: "\u{200B}", with: ""), text)
        }
    }
}
