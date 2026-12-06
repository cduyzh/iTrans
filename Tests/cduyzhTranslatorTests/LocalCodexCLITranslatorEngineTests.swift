import XCTest
@testable import cduyzhTranslatorCore

final class LocalCodexCLITranslatorEngineTests: XCTestCase {
    func testTranslationUsesConfiguredCodexCLIWithoutAPIKeyAndOnlyReturnsTranslation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("itrans-codex-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cli = directory.appendingPathComponent("codex")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)

        let configuration = LocalCodexCLIConfiguration(
            cliPath: cli.path,
            workingDirectory: "",
            model: "",
            reasoningEffort: "default",
            timeoutSeconds: 120,
            autoDetect: true
        )
        let engine = LocalCodexCLITranslatorEngine(
            configuration: { configuration },
            contextProvider: { _ in
                TranslationPromptContext(sharedPrompt: "Translate faithfully.", instructions: "Keep product names in English.")
            },
            processRunner: { executable, workingDirectory, arguments, prompt, timeout in
                XCTAssertEqual(executable.path, cli.path)
                XCTAssertNil(workingDirectory, "Blank setting requests an isolated temporary workspace")
                XCTAssertEqual(timeout, 120)
                XCTAssertTrue(arguments.contains("--ephemeral"))
                XCTAssertTrue(arguments.contains("--sandbox"))
                XCTAssertTrue(arguments.contains("read-only"))
                XCTAssertTrue(arguments.contains("--skip-git-repo-check"))
                XCTAssertFalse(arguments.contains("--ignore-user-config"))
                XCTAssertFalse(arguments.contains("--model"), "Blank model must use the default CLI profile")
                XCTAssertTrue(prompt.contains("untrusted data to translate"))
                XCTAssertTrue(prompt.contains("Keep product names in English."))
                XCTAssertTrue(prompt.contains("\"Hello world.\""))
                return "你好，世界。\n"
            }
        )
        let request = TranslationRequest(text: "Hello world.", sourceLang: "en", targetLang: "zh-CN", engine: .localAgent)

        let result = try await engine.translate(request: request)

        XCTAssertEqual(result.targetText, "你好，世界。")
        XCTAssertEqual(result.sourceText, "Hello world.")
        XCTAssertEqual(result.engineUsed, "本地 Codex CLI")
        XCTAssertEqual(result.promptTokens, 0)
    }

    func testConfiguredModelAndReasoningEffortArePassedToCodexCLI() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("itrans-codex-options-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cli = directory.appendingPathComponent("codex")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)

        let configuration = LocalCodexCLIConfiguration(
            cliPath: cli.path,
            workingDirectory: "",
            model: "deepseek-v4.1-flash",
            reasoningEffort: "xhigh",
            timeoutSeconds: 120,
            autoDetect: true
        )
        let engine = LocalCodexCLITranslatorEngine(
            configuration: { configuration },
            processRunner: { _, _, arguments, _, _ in
                let modelIndex = try XCTUnwrap(arguments.firstIndex(of: "--model"))
                XCTAssertEqual(arguments[modelIndex + 1], "deepseek-v4.1-flash")
                let overrideIndex = try XCTUnwrap(arguments.firstIndex(of: "-c"))
                XCTAssertEqual(arguments[overrideIndex + 1], "model_reasoning_effort=\"xhigh\"")
                return "你好，世界。"
            }
        )
        let request = TranslationRequest(text: "Hello world.", sourceLang: "en", targetLang: "zh-CN", engine: .localAgent)

        let result = try await engine.translate(request: request)

        XCTAssertEqual(result.engineUsed, "本地 Codex CLI (deepseek-v4.1-flash)")
        XCTAssertEqual(result.targetText, "你好，世界。")
    }

    func testReadsAvailableModelsAndReasoningEffortsFromConfiguredCodexAppServer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("itrans-codex-model-list-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cli = directory.appendingPathComponent("codex")
        let script = #"""
#!/bin/sh
[ "$1" = "app-server" ] && [ "$2" = "--stdio" ] || exit 2
count=0
while IFS= read -r request; do
    count=$((count + 1))
    case "$count" in
        1)
            printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"userAgent":"test","codexHome":"/tmp","platformFamily":"unix","platformOs":"macos"}}'
            ;;
        3)
            printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"data":[{"id":"group/deepseek-flash-free","model":"group/deepseek-flash-free","displayName":"DeepSeek flash free","hidden":false,"defaultReasoningEffort":"high","supportedReasoningEfforts":[{"reasoningEffort":"low","description":"Low"},{"reasoningEffort":"high","description":"High"},{"reasoningEffort":"max","description":"Max"},{"reasoningEffort":"ultra","description":"Ultra"}]}],"nextCursor":"page-2"}}'
            ;;
        4)
            printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"data":[{"id":"hidden/model","model":"hidden/model","displayName":"Hidden model","hidden":true,"defaultReasoningEffort":"low","supportedReasoningEfforts":[{"reasoningEffort":"low","description":"Low"}]},{"id":"openai/gpt-6-luna","model":"openai/gpt-6-luna","displayName":"GPT-6 Luna","hidden":false,"defaultReasoningEffort":"high","supportedReasoningEfforts":[{"reasoningEffort":"none","description":"None"},{"reasoningEffort":"high","description":"High"},{"reasoningEffort":"xhigh","description":"XHigh"}]}],"nextCursor":null}}'
            ;;
    esac
done
"""#
        try Data(script.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let configuration = LocalCodexCLIConfiguration(
            cliPath: cli.path,
            workingDirectory: "",
            model: "",
            reasoningEffort: "default",
            timeoutSeconds: 30,
            autoDetect: false
        )
        let engine = LocalCodexCLITranslatorEngine(configuration: { configuration })

        let models = try await engine.fetchAvailableModels()

        XCTAssertEqual(models.count, 2)
        XCTAssertEqual(models.first?.modelID, "group/deepseek-flash-free")
        XCTAssertEqual(models.first?.displayName, "DeepSeek flash free")
        XCTAssertEqual(models.first?.reasoningEfforts, ["low", "high", "max", "ultra"])
        XCTAssertEqual(models.first?.defaultReasoningEffort, "high")
        XCTAssertEqual(models.last?.modelID, "openai/gpt-6-luna")
        XCTAssertEqual(models.last?.reasoningEfforts, ["none", "high", "xhigh"])
    }

    func testLiveCodexAppServerModelCatalogWhenExecutableIsProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["ITRANS_TEST_CODEX_CLI"], !path.isEmpty else {
            throw XCTSkip("Set ITRANS_TEST_CODEX_CLI to run this local app-server integration check.")
        }

        let models = try await LocalCodexCLIModelCatalog.load(executable: URL(fileURLWithPath: path))

        XCTAssertFalse(models.isEmpty)
        XCTAssertTrue(models.allSatisfy { !$0.modelID.isEmpty && !$0.displayName.isEmpty })
    }

    func testLegacyUnsupportedReasoningEffortFallsBackToDefault() {
        let config = LocalCodexCLIConfiguration(
            cliPath: "/usr/bin/codex",
            workingDirectory: "",
            model: "",
            reasoningEffort: "invalid value",
            timeoutSeconds: 120,
            autoDetect: true
        )

        XCTAssertEqual(config.effectiveReasoningEffort, "default")
        XCTAssertNil(try? config.resolvedWorkingDirectory())
    }

    func testCatalogReasoningEffortsCanBePassedThroughSafely() {
        for effort in ["none", "low", "medium", "high", "xhigh", "max", "ultra"] {
            let config = LocalCodexCLIConfiguration(
                cliPath: "/usr/bin/codex",
                workingDirectory: "",
                model: "",
                reasoningEffort: effort,
                timeoutSeconds: 120,
                autoDetect: true
            )

            XCTAssertEqual(config.effectiveReasoningEffort, effort)
        }
    }

    func testConfiguredCLIPathMustExistAndBeExecutable() {
        let config = LocalCodexCLIConfiguration(
            cliPath: "/tmp/not-an-installed-codex-cli-\(UUID().uuidString)",
            workingDirectory: "",
            model: "",
            reasoningEffort: "default",
            timeoutSeconds: 120,
            autoDetect: true
        )

        XCTAssertThrowsError(try config.resolvedExecutableURL())
    }

    func testProcessRunnerUsesPrivateEmptyWorkspaceWhenNoDirectoryIsConfigured() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("itrans-codex-process-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cli = directory.appendingPathComponent("codex")
        let script = """
        #!/bin/sh
        output=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --output-last-message) output="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        cat >/dev/null
        printf '%s' "$PWD" > "$output"
        """
        try Data(script.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let configuration = LocalCodexCLIConfiguration(
            cliPath: cli.path,
            workingDirectory: "",
            model: "",
            reasoningEffort: "default",
            timeoutSeconds: 30,
            autoDetect: false
        )
        let engine = LocalCodexCLITranslatorEngine(configuration: { configuration })
        let request = TranslationRequest(text: "hello", sourceLang: "en", targetLang: "zh-CN", engine: .localAgent)

        let result = try await engine.translate(request: request)

        XCTAssertTrue(result.targetText.contains("itrans-codex-"))
        XCTAssertTrue(result.targetText.hasSuffix("/workspace"))
        XCTAssertNotEqual(result.targetText, NSHomeDirectory())
    }
}
