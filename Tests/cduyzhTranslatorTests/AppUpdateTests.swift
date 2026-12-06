import XCTest
@testable import cduyzhTranslatorCore

final class AppUpdateTests: XCTestCase {

    override func setUp() {
        super.setUp()
        ChangelogManager.shared.resetToDefaults()
    }

    override func tearDown() {
        ChangelogManager.shared.resetToDefaults()
        super.tearDown()
    }

    // MARK: - AppVersion 语义化版本测试
    func testVersionParsingAndFormatting() {
        let v1 = AppVersion(string: "1.0.0")
        XCTAssertNotNil(v1)
        XCTAssertEqual(v1?.major, 1)
        XCTAssertEqual(v1?.minor, 0)
        XCTAssertEqual(v1?.patch, 0)
        XCTAssertNil(v1?.prerelease)
        XCTAssertEqual(v1?.description, "1.0.0")

        let v2 = AppVersion(string: "v2.3.4-alpha.1", buildNumber: 42)
        XCTAssertNotNil(v2)
        XCTAssertEqual(v2?.major, 2)
        XCTAssertEqual(v2?.minor, 3)
        XCTAssertEqual(v2?.patch, 4)
        XCTAssertEqual(v2?.prerelease, "alpha.1")
        XCTAssertEqual(v2?.buildNumber, 42)
        XCTAssertEqual(v2?.fullDisplayString, "v2.3.4-alpha.1")
    }

    func testVersionComparison() {
        let v1_0_0 = AppVersion(string: "1.0.0")!
        let v1_0_1 = AppVersion(string: "1.0.1")!
        let v1_1_0 = AppVersion(string: "1.1.0")!
        let v2_0_0 = AppVersion(string: "2.0.0")!
        let v1_0_0_beta = AppVersion(string: "1.0.0-beta")!

        XCTAssertTrue(v1_0_0 < v1_0_1)
        XCTAssertTrue(v1_0_1 < v1_1_0)
        XCTAssertTrue(v1_1_0 < v2_0_0)
        XCTAssertTrue(v1_0_0_beta < v1_0_0)
        XCTAssertEqual(v1_0_0, AppVersion(string: "1.0.0")!)

        // Build 编号比对
        let vBuild1 = AppVersion(major: 1, minor: 0, patch: 0, buildNumber: 1)
        let vBuild2 = AppVersion(major: 1, minor: 0, patch: 0, buildNumber: 2)
        XCTAssertTrue(vBuild1 < vBuild2)
    }

    func testCurrentVersionNotNull() {
        let current = AppVersion.current
        XCTAssertGreaterThanOrEqual(current.major, 1)
        XCTAssertFalse(AppVersion.appName.isEmpty)
    }

    // MARK: - ChangelogManager 更新日志测试
    func testChangelogManager() {
        let manager = ChangelogManager.shared
        XCTAssertFalse(manager.releases.isEmpty)

        // 验证最新发布
        let latest = manager.latestRelease
        XCTAssertNotNil(latest)
        XCTAssertEqual(latest?.version, "1.1.0")
        XCTAssertFalse(latest?.highlights.isEmpty ?? true)
        XCTAssertFalse(latest?.features.isEmpty ?? true)

        // 验证根据版本号查询
        let v100 = manager.release(for: "1.0.0")
        XCTAssertNotNil(v100)
        XCTAssertEqual(v100?.version, "1.0.0")

        // 验证 Markdown 与 JSON 导出
        let markdown = manager.exportFullChangelogMarkdown()
        XCTAssertTrue(markdown.contains("极译 AI (iTrans) 更新日志与发布历史"))
        XCTAssertTrue(markdown.contains("1.0.0"))

        let json = manager.exportAsJSON()
        XCTAssertTrue(json.contains("\"version\" : \"1.0.0\"") || json.contains("\"version\": \"1.0.0\""))
    }

    func testChangelogRegisterRemoteRelease() {
        let manager = ChangelogManager.shared
        let remoteItem = ReleaseNoteItem(
            version: "9.9.9",
            buildNumber: 99,
            releaseDate: "2029-01-01",
            title: "未来版本测试",
            summary: "测试远端更新注入",
            highlights: ["未来亮点"]
        )

        manager.registerRemoteRelease(remoteItem)
        XCTAssertEqual(manager.latestRelease?.version, "9.9.9")
        XCTAssertEqual(manager.release(for: "9.9.9")?.title, "未来版本测试")
    }

    // MARK: - AppUpdateChecker 检查更新测试
    @MainActor
    func testAppUpdateCheckerEvaluateManifest() {
        let checker = AppUpdateChecker.shared
        let currentVer = AppVersion(string: "1.0.0", buildNumber: 1)!

        // 1. 发现新版本测试
        let updateManifest = UpdateManifest(
            version: "1.2.0",
            build: 10,
            releaseDate: "2026-11-01",
            title: "新版发布",
            summary: "功能优化",
            downloadUrl: "https://example.com/download"
        )
        let result1 = checker.evaluateManifest(updateManifest, currentVer: currentVer)
        XCTAssertTrue(result1.isUpdateAvailable)
        if case .updateAvailable(let latest, let curr, let note, let url) = result1 {
            XCTAssertEqual(latest.description, "1.2.0")
            XCTAssertEqual(curr.description, "1.0.0")
            XCTAssertEqual(note?.title, "新版发布")
            XCTAssertEqual(url?.absoluteString, "https://example.com/download")
        } else {
            XCTFail("应返回 updateAvailable")
        }

        // 2. 当前已是最新版本测试
        let olderManifest = UpdateManifest(
            version: "1.0.0",
            build: 1,
            releaseDate: "2026-10-16",
            title: "当前版本"
        )
        let result2 = checker.evaluateManifest(olderManifest, currentVer: currentVer)
        XCTAssertFalse(result2.isUpdateAvailable)
        if case .upToDate(let curr) = result2 {
            XCTAssertEqual(curr.description, "1.0.0")
        } else {
            XCTFail("应返回 upToDate")
        }

        // 3. 非法版本号测试
        let invalidManifest = UpdateManifest(version: "abc..def")
        let result3 = checker.evaluateManifest(invalidManifest, currentVer: currentVer)
        if case .failed = result3 {
            // 通过
        } else {
            XCTFail("应返回 failed")
        }
    }

    // MARK: - GitHub Release 响应模型解析与评估测试
    @MainActor
    func testEvaluateGitHubRelease() {
        let checker = AppUpdateChecker.shared
        let currentVer = AppVersion(string: "1.0.0", buildNumber: 1)!

        // 1. 发现 GitHub 新版本
        let newerRelease = GitHubReleaseResponse(
            tagName: "v1.0.1",
            name: "iTrans v1.0.1 体验升级",
            body: "修复状态栏悬浮面板动画轻微抖动问题",
            htmlUrl: "https://github.com/cduyzh/iTrans/releases/tag/v1.0.1",
            publishedAt: "2026-11-08T08:00:00Z",
            assets: [
                GitHubReleaseAsset(name: "iTrans-1.0.1.dmg", browserDownloadUrl: "https://github.com/cduyzh/iTrans/releases/download/v1.0.1/iTrans-1.0.1.dmg")
            ]
        )

        let result1 = checker.evaluateGitHubRelease(newerRelease, currentVer: currentVer)
        XCTAssertTrue(result1.isUpdateAvailable)
        if case .updateAvailable(let latest, let curr, let note, let url) = result1 {
            XCTAssertEqual(latest.description, "1.0.1")
            XCTAssertEqual(curr.description, "1.0.0")
            XCTAssertEqual(note?.title, "iTrans v1.0.1 体验升级")
            XCTAssertEqual(url?.absoluteString, "https://github.com/cduyzh/iTrans/releases/download/v1.0.1/iTrans-1.0.1.dmg")
        } else {
            XCTFail("应返回 updateAvailable")
        }

        // 2. 当前版本即最新版
        let sameRelease = GitHubReleaseResponse(
            tagName: "v1.0.0",
            name: "iTrans v1.0.0 正式发布",
            body: "首发版",
            htmlUrl: "https://github.com/cduyzh/iTrans/releases/tag/v1.0.0"
        )
        let result2 = checker.evaluateGitHubRelease(sameRelease, currentVer: currentVer)
        XCTAssertFalse(result2.isUpdateAvailable)
        if case .upToDate(let curr) = result2 {
            XCTAssertEqual(curr.description, "1.0.0")
        } else {
            XCTFail("应返回 upToDate")
        }
    }

    // MARK: - UpdateCheckResult 状态与描述完整性测试
    func testUpdateCheckResultStates() {
        let curr = AppVersion(string: "1.0.0")!
        let latest = AppVersion(string: "1.1.0")!

        let r1 = UpdateCheckResult.upToDate(currentVersion: curr)
        XCTAssertFalse(r1.isUpdateAvailable)
        XCTAssertTrue(r1.statusDescription.contains("当前已是最新版本"))

        let r2 = UpdateCheckResult.updateAvailable(latest: latest, current: curr, releaseNote: nil, downloadUrl: nil)
        XCTAssertTrue(r2.isUpdateAvailable)
        XCTAssertTrue(r2.statusDescription.contains("发现新版本"))

        let r3 = UpdateCheckResult.noRelease
        XCTAssertFalse(r3.isUpdateAvailable)
        XCTAssertEqual(r3.statusDescription, "暂无已发布的正式版本")

        let r4 = UpdateCheckResult.rateLimited(message: "HTTP 403")
        XCTAssertFalse(r4.isUpdateAvailable)
        XCTAssertTrue(r4.statusDescription.contains("GitHub API 请求频率受限"))

        let r5 = UpdateCheckResult.failed(error: "超时")
        XCTAssertFalse(r5.isUpdateAvailable)
        XCTAssertTrue(r5.statusDescription.contains("检查更新失败: 超时"))
    }

    // MARK: - ReleaseHistory.json 与 Info.plist 版本号真值门禁校验
    func testReleaseHistoryMatchesInfoPlist() throws {
        let rhUrl = URL(fileURLWithPath: "Resources/ReleaseHistory.json")
        let rhData = try Data(contentsOf: rhUrl)
        let json = try JSONSerialization.jsonObject(with: rhData) as? [String: Any]
        let releases = json?["releases"] as? [[String: Any]]
        XCTAssertNotNil(releases)
        XCTAssertFalse(releases?.isEmpty ?? true)

        let firstRelease = releases?[0]
        let rhVer = firstRelease?["version"] as? String
        let rhBuild = firstRelease?["build"] as? Int

        XCTAssertEqual(rhVer, "1.1.0")
        XCTAssertEqual(rhBuild, 2)

        XCTAssertTrue(releases?.contains { $0["version"] as? String == "1.0.0" } == true, "首发历史必须保留")
        // The root plist, packaged plist, history and manifest share one release version.
        for path in ["Info.plist", "Resources/Info.plist"] {
            let infoData = try Data(contentsOf: URL(fileURLWithPath: path))
            let info = try PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any]
            XCTAssertEqual(info?["CFBundleShortVersionString"] as? String, rhVer, path)
            XCTAssertEqual((info?["CFBundleVersion"] as? String).flatMap(Int.init), rhBuild, path)
        }
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "Resources/version_manifest.json"))) as? [String: Any]
        XCTAssertEqual(manifest?["version"] as? String, rhVer)
        XCTAssertEqual(manifest?["build"] as? Int, rhBuild)
    }

    // MARK: - 自动周期检查调度器生命周期测试
    @MainActor
    func testPeriodicCheckScheduler() {
        let checker = AppUpdateChecker.shared
        checker.startPeriodicCheck()
        // 确保不会崩溃并且可以安全多次调用
        checker.startPeriodicCheck()
        checker.stopPeriodicCheck()
    }

    // MARK: - 网关接口测试 (/v1/version & /v1/changelog)
    func testGatewayVersionEndpoints() async throws {
        let server = AgentGatewayServer.shared
        let testPort: UInt16 = 11989
        server.start(port: testPort)

        try await Task.sleep(nanoseconds: 300_000_000)

        // 测试 /v1/version
        let versionUrl = URL(string: "http://127.0.0.1:\(testPort)/v1/version")!
        let (verData, verResp) = try await URLSession.shared.data(from: versionUrl)
        XCTAssertEqual((verResp as? HTTPURLResponse)?.statusCode, 200)
        let verJson = try JSONSerialization.jsonObject(with: verData) as? [String: Any]
        XCTAssertNotNil(verJson?["version"])
        XCTAssertNotNil(verJson?["app_name"])

        // 测试 /v1/changelog
        let changelogUrl = URL(string: "http://127.0.0.1:\(testPort)/v1/changelog")!
        let (clData, clResp) = try await URLSession.shared.data(from: changelogUrl)
        XCTAssertEqual((clResp as? HTTPURLResponse)?.statusCode, 200)
        let clArray = try JSONSerialization.jsonObject(with: clData) as? [[String: Any]]
        XCTAssertNotNil(clArray)
        XCTAssertFalse(clArray?.isEmpty ?? true)

        server.stop()
    }

    // MARK: - 自更新状态机与守护脚本测试
    func testUpdateInstallStateTransitions() {
        var state: UpdateInstallState = .idle
        XCTAssertFalse(state.isBusy)
        XCTAssertFalse(state.isDownloading)

        state = .downloading(progress: 0.45, bytesWritten: 4500, totalBytes: 10000)
        XCTAssertTrue(state.isBusy)
        XCTAssertTrue(state.isDownloading)

        state = .extracting
        XCTAssertTrue(state.isBusy)
        XCTAssertFalse(state.isDownloading)

        state = .installing
        XCTAssertTrue(state.isBusy)
        XCTAssertFalse(state.isDownloading)

        state = .readyToRestart
        XCTAssertTrue(state.isBusy)
        XCTAssertFalse(state.isDownloading)

        state = .failed(error: "模拟网络中断")
        XCTAssertFalse(state.isBusy)
        XCTAssertFalse(state.isDownloading)
    }

    func testAtomicUpdaterScriptContent() {
        let script = AppUpdateChecker.generateAtomicUpdaterScript()
        XCTAssertTrue(script.contains("#!/bin/sh"))
        XCTAssertTrue(script.contains("kill -0 \"$PID\""))
        XCTAssertTrue(script.contains("[ \"$attempts\" -lt 75 ]"))
        XCTAssertTrue(script.contains("\"$COPY\" -R \"$SRC\" \"$STAGE\" || exit 14"))
        XCTAssertTrue(script.contains("\"$MOVE\" \"$DEST\" \"$BACKUP\""))
        XCTAssertTrue(script.contains("\"$MOVE\" \"$BACKUP\" \"$DEST\""))
        XCTAssertTrue(script.contains("\"$HDIUTIL\" detach \"$MOUNT\""))
        XCTAssertTrue(script.contains("\"$OPEN\" \"$DEST\""))
        XCTAssertTrue(script.contains("\"$WORK/updater.log\" \"$0\""))
        XCTAssertFalse(script.contains("kill -9"))
        XCTAssertFalse(script.contains("-noverify"))
    }

    private func makeFakeApp(at app: URL, marker: String, bundleID: String = "com.cduyzh.translator") throws {
        let manager = FileManager.default
        let binaryDirectory = app.appendingPathComponent("Contents/MacOS")
        try manager.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleExecutable": "iTrans", "CFBundlePackageType": "APPL"]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
        let binary = binaryDirectory.appendingPathComponent("iTrans")
        try Data("#!/bin/sh\n# \(marker)\nexit 0\n".utf8).write(to: binary)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data(marker.utf8).write(to: app.appendingPathComponent("marker"))
    }

    func testUpdateBundleValidationRejectsMissingMalformedAndMismatchedMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("iTrans.app")
        try makeFakeApp(at: app, marker: "new")
        XCTAssertEqual(try AppUpdateChecker.validateUpdateBundle(at: app, verifySignature: false), "iTrans")
        let info = app.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.removeItem(at: info)
        XCTAssertThrowsError(try AppUpdateChecker.validateUpdateBundle(at: app, verifySignature: false))
        try Data("broken plist".utf8).write(to: info)
        XCTAssertThrowsError(try AppUpdateChecker.validateUpdateBundle(at: app, verifySignature: false))
        try makeFakeApp(at: app, marker: "new", bundleID: "another.app")
        XCTAssertThrowsError(try AppUpdateChecker.validateUpdateBundle(at: app, verifySignature: false))
    }

    func testUpdateBundleValidationRejectsMissingEmptySymlinkedAndDamagedExecutable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("iTrans.app")
        try makeFakeApp(at: app, marker: "new")
        let binary = app.appendingPathComponent("Contents/MacOS/iTrans")
        // An unsigned shell fixture must not pass the production integrity check.
        XCTAssertThrowsError(try AppUpdateChecker.validateUpdateBundle(at: app))
        try FileManager.default.removeItem(at: binary)
        XCTAssertThrowsError(try AppUpdateChecker.validateUpdateBundle(at: app, verifySignature: false))
        try Data().write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        XCTAssertThrowsError(try AppUpdateChecker.validateUpdateBundle(at: app, verifySignature: false))
        try FileManager.default.removeItem(at: binary)
        try FileManager.default.createSymbolicLink(at: binary, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        XCTAssertThrowsError(try AppUpdateChecker.validateUpdateBundle(at: app, verifySignature: false))
    }

    /// Runs only inside a temporary tree. System launch, mount and signature tools are
    /// replaced in the generated test script, so these tests never open or install apps.
    private func runUpdaterScenario(copyFails: Bool = false, replacementFails: Bool = false, openFails: Bool = false) throws -> (status: Int32, marker: String, leftovers: [String]) {
        let manager = FileManager.default
        // Spaces, apostrophes and shell syntax must stay literal path characters.
        let root = manager.temporaryDirectory.appendingPathComponent("itrans test's $() \(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let work = root.appendingPathComponent("private work")
        let mount = work.appendingPathComponent("mount")
        try manager.createDirectory(at: mount, withIntermediateDirectories: true)
        let source = mount.appendingPathComponent("iTrans.app")
        let destination = root.appendingPathComponent("iTrans.app")
        try makeFakeApp(at: source, marker: "new")
        try makeFakeApp(at: destination, marker: "old")
        let dmg = work.appendingPathComponent("update.dmg")
        try Data("fixture".utf8).write(to: dmg)
        var commands = AppUpdateChecker.AtomicUpdaterCommands()
        commands.open = openFails ? "/usr/bin/false" : "/usr/bin/true"
        // A test hdiutil removes the fake mount contents, as a real detach would.
        let fakeDetach = root.appendingPathComponent("fake detach")
        try Data("#!/bin/sh\n/bin/rm -rf \"$2\"/*\nexit 0\n".utf8).write(to: fakeDetach)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeDetach.path)
        commands.hdiutil = fakeDetach.path
        commands.codesign = "/usr/bin/true"
        if copyFails { commands.copy = "/usr/bin/false" }
        if replacementFails {
            let fakeMove = root.appendingPathComponent("fake move")
            let text = """
            #!/bin/sh
            case "$1" in */staged.app) exit 1 ;; esac
            exec /bin/mv "$@"
            """
            try Data(text.utf8).write(to: fakeMove)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeMove.path)
            commands.move = fakeMove.path
        }
        let script = work.appendingPathComponent("updater.sh")
        try AppUpdateChecker.generateAtomicUpdaterScript(commands: commands).write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, "", source.path, destination.path, mount.path, dmg.path, work.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        let marker = try String(contentsOf: destination.appendingPathComponent("marker"), encoding: .utf8)
        let leftovers = try manager.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".itrans-update.") }
        XCTAssertFalse(manager.fileExists(atPath: work.path), "The owned temporary workspace should be cleaned after detach")
        return (process.terminationStatus, marker, leftovers)
    }

    func testAtomicUpdaterSuccessReplacesAppAndCleansItsTransaction() throws {
        let result = try runUpdaterScenario()
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.marker, "new")
        XCTAssertTrue(result.leftovers.isEmpty)
    }

    func testAtomicUpdaterCopyFailurePreservesInstalledApp() throws {
        let result = try runUpdaterScenario(copyFails: true)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertEqual(result.marker, "old")
        XCTAssertTrue(result.leftovers.isEmpty)
    }

    func testAtomicUpdaterRenameFailureRollsBackInstalledApp() throws {
        let result = try runUpdaterScenario(replacementFails: true)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertEqual(result.marker, "old")
        XCTAssertTrue(result.leftovers.isEmpty)
    }

    func testAtomicUpdaterLaunchFailureRollsBackInstalledApp() throws {
        let result = try runUpdaterScenario(openFails: true)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertEqual(result.marker, "old")
        XCTAssertTrue(result.leftovers.isEmpty)
    }

    @MainActor
    func testDmgDownloadAvailability() {
        let checker = AppUpdateChecker.shared
        checker.downloadURL = nil
        XCTAssertFalse(checker.isDmgDownloadAvailable)

        checker.downloadURL = URL(string: "https://github.com/cduyzh/iTrans/releases/tag/v1.0.1")
        XCTAssertFalse(checker.isDmgDownloadAvailable)

        checker.downloadURL = URL(string: "https://github.com/cduyzh/iTrans/releases/download/v1.0.1/iTrans-1.0.1.dmg")
        XCTAssertTrue(checker.isDmgDownloadAvailable)
    }

    func testSystemNotificationDeduplication() {
        let settings = AppSettings.shared
        let original = settings.lastNotifiedUpdateVersion

        settings.lastNotifiedUpdateVersion = "1.0.0"
        XCTAssertEqual(settings.lastNotifiedUpdateVersion, "1.0.0")

        settings.lastNotifiedUpdateVersion = "1.0.1"
        XCTAssertEqual(settings.lastNotifiedUpdateVersion, "1.0.1")

        settings.lastNotifiedUpdateVersion = original
    }
}
