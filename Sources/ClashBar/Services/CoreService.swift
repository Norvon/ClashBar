import Darwin
import Foundation

enum CoreLifecycleStatus: Equatable {
    case stopped
    case starting
    case running(pid: Int32)
    case failed(reason: String)
}

protocol MihomoControlling: AnyObject, Sendable {
    var status: CoreLifecycleStatus { get }
    var isRunning: Bool { get }
    var detectedBinaryPath: String? { get }
    func validateConfigAsync(configPath: String) async throws
    @discardableResult
    func startAsync(configPath: String, controller: String) async throws -> CoreLifecycleStatus
    func stop()
    func stopAsync() async
    @discardableResult
    func restartAsync(configPath: String, controller: String) async throws -> CoreLifecycleStatus

    func validateConfig(configPath: String) async throws
    @discardableResult
    func start(configPath: String, controller: String) async throws -> CoreLifecycleStatus
    func stopImmediately()
    @discardableResult
    func restart(configPath: String, controller: String) async throws -> CoreLifecycleStatus
}

extension MihomoControlling {
    func validateConfig(configPath: String) async throws {
        try await self.validateConfigAsync(configPath: configPath)
    }

    @discardableResult
    func start(configPath: String, controller: String) async throws -> CoreLifecycleStatus {
        try await self.startAsync(configPath: configPath, controller: controller)
    }

    func stopImmediately() {
        self.stop()
    }

    func stop() async {
        await self.stopAsync()
    }

    @discardableResult
    func restart(configPath: String, controller: String) async throws -> CoreLifecycleStatus {
        try await self.restartAsync(configPath: configPath, controller: controller)
    }
}

enum MihomoBinaryResolutionError: LocalizedError {
    case binaryNotFound(expectedDirectory: String)

    var errorDescription: String? {
        switch self {
        case let .binaryNotFound(expectedDirectory):
            "mihomo binary not found. Expected an executable named 'mihomo' in \(expectedDirectory)."
        }
    }
}

enum MihomoConfigValidationError: LocalizedError {
    case launchFailed(String)
    case timedOut(seconds: Int, details: String)
    case failed(exitCode: Int32, details: String)

    var errorDescription: String? {
        switch self {
        case let .launchFailed(message):
            return message
        case let .timedOut(seconds, details):
            let normalizedDetails = details.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalizedDetails.isEmpty {
                return "mihomo -t timed out after \(seconds) seconds."
            }
            return "mihomo -t timed out after \(seconds) seconds.\n\(normalizedDetails)"
        case let .failed(exitCode, details):
            let normalizedDetails = details.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalizedDetails.isEmpty {
                return "mihomo -t exited with code \(exitCode)."
            }
            return normalizedDetails
        }
    }
}

private final class LogFloodGate: @unchecked Sendable {
    private let maxLinesPerWindow = 200
    private let windowNanoseconds: UInt64 = 1_000_000_000
    private var windowStart: UInt64 = 0
    private var emitted = 0
    private var dropped = 0
    private var lastLine: String?

    func accept(_ lines: [String], now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> [String] {
        var accepted: [String] = []
        for line in lines {
            if now &- self.windowStart >= self.windowNanoseconds {
                if self.dropped > 0 {
                    accepted.append("[mihomo log] dropped \(self.dropped) flooding lines")
                }
                self.windowStart = now
                self.emitted = 0
                self.dropped = 0
                self.lastLine = nil
            }
            guard line != self.lastLine, self.emitted < self.maxLinesPerWindow else {
                self.dropped += 1
                continue
            }
            self.lastLine = line
            self.emitted += 1
            accepted.append(line)
        }
        return accepted
    }
}

private final class LineAccumulator: @unchecked Sendable {
    private var carry = Data()

    func append(_ data: Data) -> [String] {
        self.carry.append(data)
        var lines: [String] = []
        while let newlineIndex = self.carry.firstIndex(of: 0x0A) {
            let lineData = self.carry.subdata(in: self.carry.startIndex..<newlineIndex)
            self.carry.removeSubrange(self.carry.startIndex...newlineIndex)
            if let line = Self.normalize(lineData) {
                lines.append(line)
            }
        }
        return lines
    }

    func flushRemaining() -> String? {
        guard !self.carry.isEmpty else { return nil }
        let tail = self.carry
        self.carry = Data()
        return Self.normalize(tail)
    }

    private static func normalize(_ data: Data) -> String? {
        guard let raw = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private final class ProcessOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func store(_ data: Data) {
        self.lock.withLock {
            self.data = data
        }
    }

    func load() -> Data {
        self.lock.withLock {
            self.data
        }
    }
}

private final class ManagedLogPipe: @unchecked Sendable {
    private enum ReadOutcome {
        /// 读取到新日志字节。
        case data(Data)
        /// 非阻塞管道当前暂无可读字节，保留回调等待下次唤醒。
        case wouldBlock
        /// 读到 EOF 或管道错误，且当前调用方赢得关闭权，需撤销回调并关闭句柄。
        case eof
        /// 句柄已由其他路径关闭，不再访问底层 FileHandle。
        case alreadyClosed
    }

    private let lock = NSLock()
    private let handle: FileHandle
    private var isClosed = false

    init(handle: FileHandle) {
        self.handle = handle
        let fd = handle.fileDescriptor
        let flags = Darwin.fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    deinit {
        self.close()
    }

    func start(onLog: @escaping @Sendable (String) -> Void) {
        let accumulator = LineAccumulator()
        let gate = LogFloodGate()
        self.handle.readabilityHandler = { [weak self] readable in
            guard let self else { return }

            switch self.readChunkLocked(from: readable) {
            case let .data(data):
                for line in gate.accept(accumulator.append(data)) {
                    onLog(line)
                }
            case .wouldBlock, .alreadyClosed:
                return
            case .eof:
                // 在锁外撤掉 readabilityHandler 并关闭句柄，避免 EOF 持续唤醒占满 CPU 或与外部 close 冲突
                readable.readabilityHandler = nil
                try? readable.close()
                if let tail = accumulator.flushRemaining() {
                    onLog(tail)
                }
            }
        }
    }

    func close() {
        let shouldClose = self.lock.withLock { () -> Bool in
            guard !self.isClosed else { return false }
            self.isClosed = true
            return true
        }
        guard shouldClose else { return }
        self.handle.readabilityHandler = nil
        try? self.handle.close()
    }

    private func readChunkLocked(from readable: FileHandle) -> ReadOutcome {
        self.lock.withLock {
            guard !self.isClosed else {
                return .alreadyClosed
            }

            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(readable.fileDescriptor, &buffer, buffer.count)
                if count > 0 {
                    return .data(Data(buffer[0..<count]))
                }
                if count == 0 {
                    self.isClosed = true
                    return .eof
                }
                if errno == EINTR {
                    continue
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return .wouldBlock
                }
                self.isClosed = true
                return .eof
            }
        }
    }
}

final class MihomoProcessManager: MihomoControlling, @unchecked Sendable {
    private enum StartOutcome {
        /// 进程启动成功并处于运行态。
        case running(CoreLifecycleStatus)
        /// 进程在登记前即退出，需要立即补发退出通知。
        case terminatedEarly(code: Int32, intentional: Bool, pipes: [ManagedLogPipe])
        /// 启动期间收到外部 stop()，需要立即终止刚拉起的进程。
        case stopRequested
    }

    private(set) var status: CoreLifecycleStatus = .stopped
    private var process: Process?
    private var launchingProcess: Process?
    private var earlyTerminationCode: Int32?
    private var stdoutPipe: ManagedLogPipe?
    private var stderrPipe: ManagedLogPipe?
    private var intentionalStop = false
    private let lock = NSLock()
    private let fileManager: FileManager
    private let workingDirectoryManager: WorkingDirectoryManager
    private let lifecycleQueue: DispatchQueue
    private let validationQueue: DispatchQueue
    private let configValidationTimeout: TimeInterval

    var onLog: ((String) -> Void)?
    var onTermination: ((Int32) -> Void)?

    var detectedBinaryPath: String? {
        try? self.resolveMihomoBinary()
    }

    var isRunning: Bool {
        self.lock.withLock {
            self.process?.isRunning == true
        }
    }

    init(
        workingDirectoryManager: WorkingDirectoryManager = WorkingDirectoryManager(),
        fileManager: FileManager = .default,
        configValidationTimeout: TimeInterval = 10,
        lifecycleQueue: DispatchQueue? = nil,
        validationQueue: DispatchQueue? = nil)
    {
        self.workingDirectoryManager = workingDirectoryManager
        self.fileManager = fileManager
        self.configValidationTimeout = configValidationTimeout
        self.lifecycleQueue = lifecycleQueue
            ?? DispatchQueue(label: "com.clashbar.mihomo-process.operations", qos: .userInitiated)
        self.validationQueue = validationQueue
            ?? DispatchQueue(label: "com.clashbar.mihomo-process.validation", qos: .userInitiated)
    }

    deinit {
        stop()
    }

    func validateConfig(configPath: String) throws {
        let binary = try resolveMihomoBinary()

        let workingDirectoryURL = Self.resolveWorkingDirectoryURL(configPath: configPath)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.currentDirectoryURL = workingDirectoryURL
        proc.arguments = ["-d", workingDirectoryURL.path, "-f", configPath, "-t"]

        let outputPipe = Pipe()
        proc.standardOutput = outputPipe
        proc.standardError = outputPipe

        do {
            try proc.run()
        } catch {
            // 启动失败时进程不会接管写端，需手动关闭管道避免后续读取阻塞和句柄泄漏
            try? outputPipe.fileHandleForWriting.close()
            try? outputPipe.fileHandleForReading.close()
            throw MihomoConfigValidationError.launchFailed("Failed to run mihomo -t: \(error.localizedDescription)")
        }

        let readHandle = outputPipe.fileHandleForReading
        let outputBox = ProcessOutputBox()
        let outputDrainGroup = DispatchGroup()
        outputDrainGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                try? readHandle.close()
                outputDrainGroup.leave()
            }
            let outputData = (try? readHandle.readToEnd()) ?? Data()
            outputBox.store(outputData)
        }

        let didExit = self.waitForProcessExit(proc, timeout: self.configValidationTimeout)
        if !didExit {
            self.onLog?("[mihomo config test] timeout after \(self.normalizedValidationTimeoutSeconds())s")
            proc.terminate()
            if !self.waitForProcessExit(proc, timeout: 1.0) {
                _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                _ = self.waitForProcessExit(proc, timeout: 0.5)
            }
        }

        _ = outputDrainGroup.wait(timeout: .now() + 1.0)
        let outputData = outputBox.load()
        let outputText = String(data: outputData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard didExit else {
            throw MihomoConfigValidationError.timedOut(
                seconds: self.normalizedValidationTimeoutSeconds(),
                details: outputText)
        }

        guard proc.terminationStatus == 0 else {
            throw MihomoConfigValidationError.failed(exitCode: proc.terminationStatus, details: outputText)
        }

        if !outputText.isEmpty {
            self.onLog?("[mihomo config test] \(outputText)")
        }
    }

    func validateConfigAsync(configPath: String) async throws {
        try await self.runBlockingOperation(on: self.validationQueue) {
            try self.validateConfig(configPath: configPath)
        }
    }

    @discardableResult
    func start(configPath: String, controller: String) throws -> CoreLifecycleStatus {
        if let runningPid = lock.withLock({ process?.isRunning == true ? process?.processIdentifier : nil }) {
            return .running(pid: runningPid)
        }

        self.lock.withLock {
            self.intentionalStop = false
            self.status = .starting
        }

        let binary = try resolveMihomoBinary()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)

        let workingDirectoryURL = Self.resolveWorkingDirectoryURL(configPath: configPath)
        proc.currentDirectoryURL = workingDirectoryURL

        let args = ["-d", workingDirectoryURL.path, "-f", configPath, "-ext-ctl", controller]
        proc.arguments = args

        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr
        let stdoutPipe = ManagedLogPipe(handle: stdout.fileHandleForReading)
        let stderrPipe = ManagedLogPipe(handle: stderr.fileHandleForReading)
        stdoutPipe.start { [weak self] line in
            self?.onLog?(line)
        }
        stderrPipe.start { [weak self] line in
            self?.onLog?(line)
        }

        proc.terminationHandler = { [weak self] terminatedProcess in
            guard let self else { return }
            let code = terminatedProcess.terminationStatus
            self.handleProcessTermination(terminatedProcess, code: code)
        }

        // 在 proc.run() 前登记 launchingProcess，防止子进程秒退时 terminationHandler 丢事件
        self.lock.withLock {
            self.launchingProcess = proc
            self.earlyTerminationCode = nil
            self.stdoutPipe = stdoutPipe
            self.stderrPipe = stderrPipe
        }

        do {
            try proc.run()
            let outcome = self.lock.withLock { () -> StartOutcome in
                self.launchingProcess = nil
                if let earlyCode = self.earlyTerminationCode {
                    let intentional = self.intentionalStop
                    self.earlyTerminationCode = nil
                    self.intentionalStop = false
                    self.process = nil
                    self.status = .stopped
                    return .terminatedEarly(
                        code: earlyCode,
                        intentional: intentional,
                        pipes: self.detachPipeHandlesLocked())
                }

                let runningStatus = CoreLifecycleStatus.running(pid: proc.processIdentifier)
                self.process = proc
                self.status = runningStatus
                if self.intentionalStop {
                    return .stopRequested
                }
                return .running(runningStatus)
            }

            switch outcome {
            case let .terminatedEarly(code, intentional, pipes):
                self.closePipes(pipes)
                self.notifyProcessTermination(code: code, intentional: intentional)
                return .stopped
            case .stopRequested:
                self.stop()
                return .stopped
            case let .running(runningStatus):
                let startMessage =
                    "[mihomo started] pid=\(proc.processIdentifier) " +
                    "controller=\(controller) " +
                    "binary=\(binary) " +
                    "workdir=\(workingDirectoryURL.path)"
                self.onLog?(startMessage)
                return runningStatus
            }
        } catch {
            let reason = "Failed to launch mihomo: \(error.localizedDescription)"
            let pipes = self.lock.withLock { () -> [ManagedLogPipe] in
                self.launchingProcess = nil
                self.earlyTerminationCode = nil
                self.status = .failed(reason: reason)
                self.intentionalStop = false
                return self.detachPipeHandlesLocked()
            }
            self.closePipes(pipes)
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForWriting.close()
            self.onLog?("[mihomo error] \(reason)")
            throw error
        }
    }

    @discardableResult
    func startAsync(configPath: String, controller: String) async throws -> CoreLifecycleStatus {
        try await self.runBlockingOperation(on: self.lifecycleQueue) {
            try self.start(configPath: configPath, controller: controller)
        }
    }

    func stop() {
        let running: Process? = self.lock.withLock {
            self.intentionalStop = true
            return self.process
        }

        guard let running else {
            let pipes = self.lock.withLock { () -> [ManagedLogPipe] in
                guard self.launchingProcess == nil else {
                    return []
                }
                self.status = .stopped
                self.intentionalStop = false
                return self.detachPipeHandlesLocked()
            }
            self.closePipes(pipes)
            return
        }

        guard running.isRunning else {
            self.handleProcessTermination(running, code: running.terminationStatus)
            return
        }

        self.onLog?("[mihomo stop] terminate signal sent pid=\(running.processIdentifier)")
        running.terminate()

        if self.waitForProcessExit(running, timeout: 2.0) {
            self.handleProcessTermination(running, code: running.terminationStatus)
            return
        }

        self.onLog?("[mihomo stop] force kill pid=\(running.processIdentifier)")
        _ = Darwin.kill(running.processIdentifier, SIGKILL)
        // 未确认退出前读取 terminationStatus 会抛出不可捕获的 NSInvalidArgumentException
        let exitCode = self.waitForProcessExit(running, timeout: 1.0) ? running.terminationStatus : nil
        self.handleProcessTermination(running, code: exitCode)
    }

    func stopAsync() async {
        await self.runBlockingOperation(on: self.lifecycleQueue) {
            self.stop()
        }
    }

    @discardableResult
    func restart(configPath: String, controller: String) throws -> CoreLifecycleStatus {
        self.stop()
        return try self.start(configPath: configPath, controller: controller)
    }

    @discardableResult
    func restartAsync(configPath: String, controller: String) async throws -> CoreLifecycleStatus {
        try await self.runBlockingOperation(on: self.lifecycleQueue) {
            try self.restart(configPath: configPath, controller: controller)
        }
    }

    private func handleProcessTermination(_ terminatedProcess: Process, code: Int32?) {
        let outcome = self.lock.withLock { () -> (handled: Bool, intentional: Bool, pipes: [ManagedLogPipe]) in
            if self.process == nil, self.launchingProcess === terminatedProcess {
                if let code {
                    self.earlyTerminationCode = code
                }
                return (false, false, [])
            }

            guard let current = self.process, current === terminatedProcess else {
                return (false, false, [])
            }

            let intentional = self.intentionalStop
            self.intentionalStop = false
            self.process = nil
            self.status = .stopped
            return (true, intentional, self.detachPipeHandlesLocked())
        }

        guard outcome.handled else { return }

        self.closePipes(outcome.pipes)
        self.notifyProcessTermination(code: code, intentional: outcome.intentional)
    }

    private func notifyProcessTermination(code: Int32?, intentional: Bool) {
        if intentional {
            let exitDescription = code.map(String.init) ?? "unknown"
            self.onLog?("[mihomo stopped] exit=\(exitDescription)")
        } else {
            let resolvedCode = code ?? -1
            self.onLog?("[mihomo terminated] exit=\(resolvedCode)")
            self.onTermination?(resolvedCode)
        }
    }

    private func waitForProcessExit(_ process: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            usleep(50000)
        }
        return !process.isRunning
    }

    private func runBlockingOperation<Value: Sendable>(
        on queue: DispatchQueue,
        _ operation: @escaping @Sendable () throws -> Value) async throws -> Value
    {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    try continuation.resume(returning: operation())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func runBlockingOperation(
        on queue: DispatchQueue,
        _ operation: @escaping @Sendable () -> Void) async
    {
        await withCheckedContinuation { continuation in
            queue.async {
                operation()
                continuation.resume()
            }
        }
    }

    private func normalizedValidationTimeoutSeconds() -> Int {
        max(1, Int(self.configValidationTimeout.rounded(.awayFromZero)))
    }

    private func resolveMihomoBinary() throws -> String {
        try self.workingDirectoryManager.bootstrapDirectories(fileManager: self.fileManager)

        let managedBinaryPath = self.workingDirectoryManager.managedMihomoBinaryURL.path

        if self.fileManager.fileExists(atPath: managedBinaryPath) {
            try self.ensureExecutableIfNeeded(at: managedBinaryPath)
            if self.fileManager.isExecutableFile(atPath: managedBinaryPath) {
                try self.validateBinarySecurity(at: managedBinaryPath)
                return managedBinaryPath
            }
        }

        if let bundledBinaryPath = self.firstBundledExecutableBinaryPath() {
            try self.validateBinarySecurity(at: bundledBinaryPath)
            let migratedBinaryPath = try self.copyBundledBinaryToManagedCore(
                bundledPath: bundledBinaryPath,
                managedPath: managedBinaryPath)
            try self.validateBinarySecurity(at: migratedBinaryPath)
            return migratedBinaryPath
        }

        guard let bundledCompressedBinaryPath = self.firstBundledCompressedBinaryPath() else {
            throw MihomoBinaryResolutionError.binaryNotFound(
                expectedDirectory: self.workingDirectoryManager.coreDirectoryURL.path)
        }

        try self.validateBinarySecurity(at: bundledCompressedBinaryPath)
        let migratedBinaryPath = try self.decompressBundledBinaryToManagedCore(
            compressedPath: bundledCompressedBinaryPath,
            managedPath: managedBinaryPath)
        try self.validateBinarySecurity(at: migratedBinaryPath)
        return migratedBinaryPath
    }

    private func firstBundledExecutableBinaryPath() -> String? {
        for candidate in self.bundledBinaryCandidates() where self.fileManager.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    private func firstBundledCompressedBinaryPath() -> String? {
        for candidate in self.bundledCompressedBinaryCandidates() where self.fileManager.fileExists(atPath: candidate) {
            return candidate
        }
        return nil
    }

    private func bundledBinaryCandidates() -> [String] {
        Self.bundledBinaryCandidates(binaryName: "mihomo")
    }

    private func bundledCompressedBinaryCandidates() -> [String] {
        Self.bundledBinaryCandidates(binaryName: "mihomo.gz")
    }

    private static func bundledBinaryCandidates(binaryName: String) -> [String] {
        let resourceRoots = AppResourceBundleLocator.candidateResourceRoots()
        let relativeLayouts = ["bin/\(binaryName)", "Resources/bin/\(binaryName)", binaryName]

        var deduplicated: [String] = []
        var seen = Set<String>()
        for root in resourceRoots {
            for relative in relativeLayouts {
                let normalized = root.appendingPathComponent(relative).standardizedFileURL.path
                if seen.insert(normalized).inserted {
                    deduplicated.append(normalized)
                }
            }
        }
        return deduplicated
    }

    private func copyBundledBinaryToManagedCore(bundledPath: String, managedPath: String) throws -> String {
        if self.fileManager.fileExists(atPath: managedPath) {
            try self.fileManager.removeItem(atPath: managedPath)
        }

        do {
            try self.fileManager.copyItem(atPath: bundledPath, toPath: managedPath)
            self.onLog?("[mihomo binary] copied bundled core to \(managedPath)")
            try self.ensureExecutableIfNeeded(at: managedPath)
            return managedPath
        } catch {
            throw NSError(
                domain: "ClashBar.Core",
                code: 500,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "failed to migrate mihomo binary to \(managedPath): \(error.localizedDescription)",
                ])
        }
    }

    private func decompressBundledBinaryToManagedCore(compressedPath: String, managedPath: String) throws -> String {
        let temporaryPath = managedPath + ".tmp"
        if self.fileManager.fileExists(atPath: temporaryPath) {
            try self.fileManager.removeItem(atPath: temporaryPath)
        }
        if self.fileManager.fileExists(atPath: managedPath) {
            try self.fileManager.removeItem(atPath: managedPath)
        }

        self.fileManager.createFile(atPath: temporaryPath, contents: nil)
        let outputURL = URL(fileURLWithPath: temporaryPath)
        let outputHandle = try FileHandle(forWritingTo: outputURL)
        let errorPipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        process.arguments = ["-c", compressedPath]
        process.standardOutput = outputHandle
        process.standardError = errorPipe

        do {
            try process.run()
            process.waitUntilExit()
            try outputHandle.close()

            guard process.terminationStatus == 0 else {
                let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
                let errorText = String(data: errorData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown error"
                try? self.fileManager.removeItem(atPath: temporaryPath)
                throw NSError(
                    domain: "ClashBar.Core",
                    code: 500,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "failed to decompress bundled mihomo binary from \(compressedPath): \(errorText)",
                    ])
            }

            try self.fileManager.moveItem(atPath: temporaryPath, toPath: managedPath)
            self.onLog?("[mihomo binary] decompressed bundled core to \(managedPath)")
            try self.ensureExecutableIfNeeded(at: managedPath)
            return managedPath
        } catch {
            try? outputHandle.close()
            try? self.fileManager.removeItem(atPath: temporaryPath)
            if let error = error as NSError?, error.domain == "ClashBar.Core" {
                throw error
            }
            throw NSError(
                domain: "ClashBar.Core",
                code: 500,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "failed to migrate compressed mihomo binary to \(managedPath): \(error.localizedDescription)",
                ])
        }
    }

    private func ensureExecutableIfNeeded(at path: String) throws {
        guard self.fileManager.fileExists(atPath: path) else {
            throw NSError(
                domain: "ClashBar.Core",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "mihomo binary not found at \(path)"])
        }

        guard !self.fileManager.isExecutableFile(atPath: path) else { return }
        try self.fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    private func validateBinarySecurity(at path: String) throws {
        let url = URL(fileURLWithPath: path)
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])

        if values.isSymbolicLink == true {
            throw NSError(
                domain: "ClashBar.Core",
                code: 403,
                userInfo: [NSLocalizedDescriptionKey: "mihomo binary path must not be a symbolic link: \(path)"])
        }
        if values.isRegularFile != true {
            throw NSError(
                domain: "ClashBar.Core",
                code: 403,
                userInfo: [NSLocalizedDescriptionKey: "mihomo binary must be a regular file: \(path)"])
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        let uid = Int(getuid())
        if let owner = attrs[.ownerAccountID] as? NSNumber {
            let ownerID = owner.intValue
            if ownerID != 0, ownerID != uid {
                throw NSError(
                    domain: "ClashBar.Core",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "mihomo binary owner must be current user or root: \(path)"])
            }
        }

        if let perm = attrs[.posixPermissions] as? NSNumber {
            let mode = perm.intValue
            if (mode & 0o022) != 0 {
                throw NSError(
                    domain: "ClashBar.Core",
                    code: 403,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "mihomo binary permissions are too permissive " +
                            "(writable by group/others): \(path)",
                    ])
            }
        }
    }

    private static func resolveWorkingDirectoryURL(configPath: String) -> URL {
        let configDirectoryURL = URL(fileURLWithPath: configPath)
            .standardizedFileURL
            .deletingLastPathComponent()
            .resolvingSymlinksInPath()
        if configDirectoryURL.lastPathComponent == "config" {
            return configDirectoryURL.deletingLastPathComponent()
        }
        return configDirectoryURL
    }

    private func detachPipeHandlesLocked() -> [ManagedLogPipe] {
        let pipes = [self.stdoutPipe, self.stderrPipe].compactMap(\.self)
        self.stdoutPipe = nil
        self.stderrPipe = nil
        return pipes
    }

    private func closePipes(_ pipes: [ManagedLogPipe]) {
        for pipe in pipes {
            pipe.close()
        }
    }
}
