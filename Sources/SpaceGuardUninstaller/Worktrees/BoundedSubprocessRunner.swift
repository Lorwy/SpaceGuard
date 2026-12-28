import Darwin
import Foundation
import os

/// 安全有界子进程执行器：
/// - 固定可执行文件路径与参数数组，禁止经由 shell 解释器拼接命令；
/// - 并发排空 stdout/stderr 管道，消除缓冲区写满导致的父子进程死锁；
/// - 显式追踪输出是否发生截断或管道读取失败（`isCompleteOutput`），安全关键校验绝不把截断输出当成完整结果；
/// - 超时或 `Task.isCancelled` 时优雅终止（`SIGTERM` → `SIGKILL`）。
public enum BoundedSubprocessRunner {
    /// 单次子进程调用的结构化执行结果。
    public struct Result: Sendable, Equatable {
        public let exitCode: Int32
        public let timedOut: Bool
        public let cancelled: Bool
        public let stdout: String
        public let stderr: String
        public let stdoutTruncated: Bool
        public let stderrTruncated: Bool
        public let pipeReadFailed: Bool

        public init(
            exitCode: Int32,
            timedOut: Bool,
            cancelled: Bool,
            stdout: String,
            stderr: String,
            stdoutTruncated: Bool = false,
            stderrTruncated: Bool = false,
            pipeReadFailed: Bool = false
        ) {
            self.exitCode = exitCode
            self.timedOut = timedOut
            self.cancelled = cancelled
            self.stdout = stdout
            self.stderr = stderr
            self.stdoutTruncated = stdoutTruncated
            self.stderrTruncated = stderrTruncated
            self.pipeReadFailed = pipeReadFailed
        }

        /// 输出是否完整可信（未超时、未取消、未截断且管道读取无失败）。
        public var isCompleteOutput: Bool {
            !timedOut && !cancelled && !stdoutTruncated && !stderrTruncated && !pipeReadFailed
        }

        /// 合并后的诊断文本。
        public var combinedOutput: String {
            if stderr.isEmpty { return stdout }
            if stdout.isEmpty { return stderr }
            return stdout + "\n" + stderr
        }
    }

    private struct PipeCaptureState: Sendable {
        var data = Data()
        var truncated = false
        var readFailed = false
    }

    /// 默认单通道输出捕获上限（64 KiB，供一般 CLI 诊断使用）。
    public static let defaultMaxOutputBytes = 64 * 1024

    /// 执行只读或受控子进程并捕获有界 stdout/stderr（保留原始字节；`trimStdout: false` 供 `-z` NUL 分隔输出使用）。
    public static func run(
        executable: String,
        arguments: [String],
        currentDirectoryPath: String? = nil,
        environmentOverrides: [String: String] = [:],
        timeoutSeconds: TimeInterval = 15,
        maxOutputBytes: Int = defaultMaxOutputBytes,
        trimStdout: Bool = true
    ) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let currentDirectoryPath {
            process.currentDirectoryURL = URL(fileURLWithPath: currentDirectoryPath, isDirectory: true)
        }
        if !environmentOverrides.isEmpty {
            var env = ProcessInfo.processInfo.environment
            for (key, value) in environmentOverrides {
                env[key] = value
            }
            process.environment = env
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let clampedLimit = max(1024, maxOutputBytes)
        let stdoutState = OSAllocatedUnfairLock<PipeCaptureState>(initialState: PipeCaptureState())
        let stderrState = OSAllocatedUnfairLock<PipeCaptureState>(initialState: PipeCaptureState())
        let readGroup = DispatchGroup()

        Self.drainPipe(stdoutPipe.fileHandleForReading, into: stdoutState, limit: clampedLimit, group: readGroup)
        Self.drainPipe(stderrPipe.fileHandleForReading, into: stderrState, limit: clampedLimit, group: readGroup)

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            _ = readGroup.wait(timeout: .now() + .seconds(2))
            throw error
        }

        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let effectiveTimeout = max(0.2, timeoutSeconds)
        let deadline = Date().addingTimeInterval(effectiveTimeout)
        var timedOut = false
        var cancelled = false

        while process.isRunning {
            if Task.isCancelled {
                cancelled = true
                terminateGracefully(process)
                break
            }
            if Date() >= deadline {
                timedOut = true
                terminateGracefully(process)
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        process.waitUntilExit()
        let drainTimedOut = (readGroup.wait(timeout: .now() + .seconds(2)) == .timedOut)

        let outCapture = stdoutState.withLock { $0 }
        let errCapture = stderrState.withLock { $0 }

        let rawOut = String(decoding: outCapture.data, as: UTF8.self)
        let outText = trimStdout ? rawOut.trimmingCharacters(in: .whitespacesAndNewlines) : rawOut
        let errText = String(decoding: errCapture.data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return Result(
            exitCode: process.terminationStatus,
            timedOut: timedOut,
            cancelled: cancelled,
            stdout: outText,
            stderr: errText,
            stdoutTruncated: outCapture.truncated,
            stderrTruncated: errCapture.truncated,
            pipeReadFailed: outCapture.readFailed || errCapture.readFailed || drainTimedOut
        )
    }

    /// 探测本机真实可用的 `git` 可执行文件路径，避免触发 macOS Xcode CLT 安装弹窗。
    public static func resolveRealGitExecutable(
        fileManager: FileManager = .default
    ) -> String? {
        let directCandidates = [
            "/opt/homebrew/bin/git",
            "/usr/local/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
            "/Applications/Xcode-beta.app/Contents/Developer/usr/bin/git"
        ]
        for candidate in directCandidates where fileManager.isExecutableFile(atPath: candidate) {
            return candidate
        }

        if let devDir = readSymlinkTarget(atPath: "/var/db/xcode_select_link") {
            let linkedGit = (devDir as NSString).appendingPathComponent("usr/bin/git")
            if fileManager.isExecutableFile(atPath: linkedGit) {
                return linkedGit
            }
        }
        return nil
    }

    /// 探测本机常见路径及 `PATH` 内的 CLI 工具可执行文件（如 `gh`、`glab`）。
    public static func resolveCLIExecutable(
        named name: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        fileManager: FileManager = .default
    ) -> String? {
        guard !name.isEmpty, !name.contains("/") else { return nil }
        var candidates: [String] = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "\(homeDirectory)/.local/bin/\(name)",
            "\(homeDirectory)/bin/\(name)",
            "/opt/local/bin/\(name)",
            "/usr/bin/\(name)"
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let path = "\(dir)/\(name)"
                if !candidates.contains(path) {
                    candidates.append(path)
                }
            }
        }
        for candidate in candidates where fileManager.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    /// 供所有只读或安全 Git 子进程使用的无交互、零可选锁环境变量。
    public static let nonInteractiveGitEnvironment: [String: String] = [
        "GIT_TERMINAL_PROMPT": "0",
        "GCM_INTERACTIVE": "never",
        "GIT_ASKPASS": "/usr/bin/true",
        "SSH_ASKPASS": "/usr/bin/true",
        "LC_ALL": "C"
    ]

    // MARK: - 内部管道与进程辅助

    private static func drainPipe(
        _ handle: FileHandle,
        into lock: OSAllocatedUnfairLock<PipeCaptureState>,
        limit: Int,
        group: DispatchGroup
    ) {
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer {
                try? handle.close()
                group.leave()
            }
            while true {
                do {
                    guard let chunk = try handle.read(upToCount: 16 * 1024), !chunk.isEmpty else {
                        break
                    }
                    lock.withLock { state in
                        let remaining = limit - state.data.count
                        if remaining <= 0 {
                            state.truncated = true
                        } else if chunk.count > remaining {
                            state.data.append(chunk.prefix(remaining))
                            state.truncated = true
                        } else {
                            state.data.append(chunk)
                        }
                    }
                } catch {
                    lock.withLock { state in
                        state.readFailed = true
                    }
                    break
                }
            }
        }
    }

    private static func terminateGracefully(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let graceDeadline = Date().addingTimeInterval(0.5)
        while process.isRunning && Date() < graceDeadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
        }
    }

    private static func readSymlinkTarget(atPath path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = Darwin.readlink(path, &buffer, buffer.count - 1)
        guard length > 0 else { return nil }
        buffer[length] = 0
        return buffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return nil }
            return String(cString: base)
        }
    }
}
