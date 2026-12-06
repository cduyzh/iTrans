import XCTest
@testable import cduyzhTranslatorCore

final class LocalAgentReasoningOptionsTests: XCTestCase {
    private func model(_ efforts: [String]) -> LocalCodexCLIModelChoice {
        LocalCodexCLIModelChoice(modelID: "provider/model", displayName: "Model", reasoningEfforts: efforts, defaultReasoningEffort: "high")
    }

    func testNoneIsSelectableOnlyWhenSelectedModelAdvertisesSupport() {
        let supported = model(["none", "low", "high", "max"])
        let menu = LocalAgentReasoningOptions(model: supported, transport: .magpie, currentEffort: "none")
        XCTAssertTrue(supported.supportsNoReasoning)
        XCTAssertEqual(menu.options.first { $0.0 == "none" }?.1, "不思考（None）")
        XCTAssertFalse(menu.disabledValues.contains("none"))
        XCTAssertNil(menu.resetNotice)
    }

    func testFreeGroupCannotPresentLowAsDisabledReasoning() {
        let group = model(["low", "high", "max"])
        let menu = LocalAgentReasoningOptions(model: group, transport: .magpie, currentEffort: "low")
        XCTAssertFalse(group.supportsNoReasoning)
        XCTAssertEqual(menu.options.map(\.0), ["default", "none", "low", "high", "max"])
        XCTAssertEqual(menu.disabledValues, ["none"])
        XCTAssertTrue(menu.explanation.contains("Low 仍包含思考"))
        XCTAssertNil(menu.resetNotice)
    }

    func testUnknownModelDoesNotBorrowCapabilitiesOrOverwriteSavedChoice() {
        let menu = LocalAgentReasoningOptions(model: nil, transport: .cli, currentEffort: "ultra")
        XCTAssertEqual(menu.options.map(\.0), ["default", "none", "ultra"])
        XCTAssertEqual(menu.options.first?.1, "跟随 CLI 默认")
        XCTAssertEqual(menu.disabledValues, ["none", "ultra"])
        XCTAssertNil(menu.resetNotice, "A failed scan or a custom model must preserve the saved choice")
    }

    func testUnsupportedSavedNoneRequiresAnExplicitResetNotice() {
        let menu = LocalAgentReasoningOptions(model: model(["low", "high"]), transport: .magpie, currentEffort: "none")
        XCTAssertNotNil(menu.resetNotice)
        XCTAssertTrue(menu.resetNotice?.contains("不思考（None）") == true)
        XCTAssertTrue(menu.resetNotice?.contains("默认不等于不思考") == true)
    }

    func testSavedNoneOnUnknownModelIsExplicitlyUnconfirmed() {
        let menu = LocalAgentReasoningOptions(model: nil, transport: .cli, currentEffort: "none")
        XCTAssertTrue(menu.options.first { $0.0 == "none" }?.1.contains("未确认支持") == true)
        XCTAssertTrue(menu.disabledValues.contains("none"))
        XCTAssertTrue(menu.explanation.contains("不代表已成功关闭思考"))
        XCTAssertNil(menu.resetNotice, "Do not overwrite a saved preference merely because a scan is unavailable")
    }

    func testDynamicLevelsAreDeduplicatedAndPreserveNewCapabilities() {
        let menu = LocalAgentReasoningOptions(model: model(["ultra", "max", "none", "high", "ultra", "future_effort"]), transport: .magpie, currentEffort: "max")
        XCTAssertEqual(menu.options.map(\.0), ["default", "none", "high", "max", "ultra", "future_effort"])
        XCTAssertTrue(menu.disabledValues.isEmpty)
        XCTAssertFalse(menu.options.contains { $0.0 == "low" })
        XCTAssertNil(menu.resetNotice)
    }

    func testEmptyCapabilitiesDoNotClaimThinkingCanBeDisabled() {
        let menu = LocalAgentReasoningOptions(model: model([]), transport: .magpie, currentEffort: "default")
        XCTAssertEqual(menu.options.map(\.0), ["default", "none"])
        XCTAssertEqual(menu.disabledValues, ["none"])
        XCTAssertNil(menu.resetNotice)
    }
}
