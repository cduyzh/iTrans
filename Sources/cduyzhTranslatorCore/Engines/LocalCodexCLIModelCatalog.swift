import Foundation
import Darwin

struct LocalCodexCLIModelChoice: Identifiable, Hashable, Sendable {
    let modelID: String
    let displayName: String
    let reasoningEfforts: [String]
    let defaultReasoningEffort: String

    var id: String { modelID }

    var supportsNoReasoning: Bool { reasoningEfforts.contains("none") }

    var menuTitle: String {
        displayName == modelID ? modelID : "\(displayName) · \(modelID)"
    }
}

enum LocalCodexCLIModelCatalogError: LocalizedError {
    case timeout
    case processFailed
    case invalidResponse
    case serverError

    var errorDescription: String? {
        switch self {
        case .timeout:
            return "读取本机 Codex 模型列表超时，请检查 CLI 安装和登录状态后重试。"
        case .processFailed:
            return "本机 Codex CLI 无法读取模型列表，请检查 CLI 路径和配置。"
        case .invalidResponse:
            return "本机 Codex CLI 返回的模型列表格式无法识别。"
        case .serverError:
            return "本机 Codex CLI 的模型列表接口返回错误，请检查 CLI 配置后重试。"
        }
    }
}

/// Reads the model catalog exposed by the same Codex CLI executable used for translation.
/// The app-server process inherits HOME/CODEX_HOME, but runs in a private empty directory.
enum LocalCodexCLIModelCatalog {
    private static let timeout: TimeInterval = 20
    private static let maximumResponseBytes = 8 * 1_024 * 1_024

    static func load(executable: URL) async throws -> [LocalCodexCLIModelChoice] {
        try await Task.detached(priority: .userInitiated) {
            try query(executable: executable)
        }.value
    }

    private static func query(executable: URL) throws -> [LocalCodexCLIModelChoice] {
        let fileManager = FileManager.default
        let temporaryDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("itrans-codex-models-\(UUID().uuidString)", isDirectory: true)
        let workspace = temporaryDirectory.appendingPathComponent("workspace", isDirectory: true)
        try fileManager.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: temporaryDirectory) }

        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        process.executableURL = executable
        process.arguments = ["app-server", "--stdio"]
        process.currentDirectoryURL = workspace
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice

        var environment = ProcessInfo.processInfo.environment
        let executableDirectories = [
            executable.deletingLastPathComponent().path,
            executable.resolvingSymlinksInPath().deletingLastPathComponent().path
        ]
        let existingPath = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = (executableDirectories + [existingPath]).joined(separator: ":")
        if environment["HOME"] == nil { environment["HOME"] = NSHomeDirectory() }
        process.environment = environment

        do {
            try process.run()
        } catch {
            throw LocalCodexCLIModelCatalogError.processFailed
        }

        defer {
            inputPipe.fileHandleForWriting.closeFile()
            outputPipe.fileHandleForReading.closeFile()
            if process.isRunning {
                process.terminate()
                let processID = process.processIdentifier
                let forceStop = DispatchWorkItem {
                    if process.isRunning { _ = Darwin.kill(processID, SIGKILL) }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1, execute: forceStop)
                process.waitUntilExit()
                forceStop.cancel()
            }
        }

        let deadline = Date().addingTimeInterval(timeout)
        var buffer = Data()
        let outputDescriptor = outputPipe.fileHandleForReading.fileDescriptor

        try write(
            [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": [
                    "clientInfo": [
                        "name": "itrans",
                        "title": "iTrans",
                        "version": "1.0.0"
                    ]
                ]
            ],
            to: inputPipe.fileHandleForWriting
        )
        let initialize = try readResponse(id: 1, from: outputDescriptor, buffer: &buffer, deadline: deadline)
        guard initialize["error"] == nil else { throw LocalCodexCLIModelCatalogError.serverError }

        try write(
            ["jsonrpc": "2.0", "method": "initialized", "params": [:]],
            to: inputPipe.fileHandleForWriting
        )
        var rawModels: [[String: Any]] = []
        var cursor: String?
        var requestID = 2
        repeat {
            var params: [String: Any] = ["limit": 200, "includeHidden": false]
            if let cursor { params["cursor"] = cursor }
            try write(
                ["jsonrpc": "2.0", "id": requestID, "method": "model/list", "params": params],
                to: inputPipe.fileHandleForWriting
            )
            let response = try readResponse(id: requestID, from: outputDescriptor, buffer: &buffer, deadline: deadline)
            guard response["error"] == nil,
                  let result = response["result"] as? [String: Any],
                  let page = result["data"] as? [[String: Any]] else {
                throw LocalCodexCLIModelCatalogError.serverError
            }
            rawModels.append(contentsOf: page)
            cursor = result["nextCursor"] as? String
            requestID += 1
            guard requestID < 22 || cursor == nil else { throw LocalCodexCLIModelCatalogError.invalidResponse }
        } while cursor != nil

        var choices: [LocalCodexCLIModelChoice] = []
        var seenModelIDs = Set<String>()
        for rawModel in rawModels {
            let modelID = (rawModel["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? (rawModel["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? ""
            guard !modelID.isEmpty, seenModelIDs.insert(modelID).inserted else { continue }
            let isHidden = rawModel["hidden"] as? Bool ?? false
            guard !isHidden else { continue }

            let displayName = (rawModel["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedDisplayName = displayName.flatMap { $0.isEmpty ? nil : $0 } ?? modelID
            let efforts = (rawModel["supportedReasoningEfforts"] as? [[String: Any]] ?? [])
                .compactMap { $0["reasoningEffort"] as? String }
                .filter(isSafeConfigToken)
            choices.append(
                LocalCodexCLIModelChoice(
                    modelID: modelID,
                    displayName: resolvedDisplayName,
                    reasoningEfforts: efforts,
                    defaultReasoningEffort: rawModel["defaultReasoningEffort"] as? String ?? ""
                )
            )
        }
        guard !choices.isEmpty else { throw LocalCodexCLIModelCatalogError.invalidResponse }
        return choices
    }

    private static func write(_ message: [String: Any], to handle: FileHandle) throws {
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        } catch {
            throw LocalCodexCLIModelCatalogError.invalidResponse
        }
        handle.write(data)
        handle.write(Data([0x0A]))
    }

    private static func readResponse(
        id: Int,
        from descriptor: Int32,
        buffer: inout Data,
        deadline: Date
    ) throws -> [String: Any] {
        let newline = Data([0x0A])
        while Date() < deadline {
            if let range = buffer.range(of: newline) {
                let line = Data(buffer[..<range.lowerBound])
                buffer.removeSubrange(..<range.upperBound)
                guard !line.isEmpty else { continue }
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                if (object["id"] as? Int) == id { return object }
                continue
            }

            var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            let remainingMilliseconds = Int32(max(1, min(1_000, Int(deadline.timeIntervalSinceNow * 1_000))))
            let pollResult = Darwin.poll(&pollDescriptor, 1, remainingMilliseconds)
            if pollResult < 0 {
                if errno == EINTR { continue }
                throw LocalCodexCLIModelCatalogError.processFailed
            }
            if pollResult == 0 { continue }

            var chunk = [UInt8](repeating: 0, count: 4_096)
            let count = chunk.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw LocalCodexCLIModelCatalogError.processFailed
            }
            if count == 0 { throw LocalCodexCLIModelCatalogError.processFailed }
            buffer.append(contentsOf: chunk.prefix(count))
            guard buffer.count <= maximumResponseBytes else {
                throw LocalCodexCLIModelCatalogError.invalidResponse
            }
        }
        throw LocalCodexCLIModelCatalogError.timeout
    }

    private static func isSafeConfigToken(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z][A-Za-z0-9_-]{0,31}$", options: .regularExpression) != nil
    }
}
