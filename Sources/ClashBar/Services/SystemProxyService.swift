import Foundation
import ProxyHelperShared
import Security

enum SystemProxyHelperFailureReason: String, Equatable, Sendable {
    case helperNotRegistered
    case helperStartTimedOut
    case helperConnectionFailed
    case helperOperationFailed
    case appNotInApplications
    case helperNotBundled
    case helperAuthorizationCancelled
    case helperInstallFailed
    case unknown
}

struct SystemProxyHelperHealthSnapshot: Equatable, Sendable {
    let helperInstalled: Bool
    let processRunning: Bool
    let failureReason: SystemProxyHelperFailureReason?
    let rawMessage: String?
}

enum SystemProxyServiceError: LocalizedError {
    case invalidHost
    case invalidPort
    case helperNotBundled
    case helperRequiresInstallToApplications
    case helperNotRegistered
    case helperStartTimedOut
    case helperAuthorizationCancelled
    case helperInstallFailed(String)
    case helperConnectionFailed(String)
    case helperOperationFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidHost:
            "Invalid proxy host."
        case .invalidPort:
            "Invalid proxy port."
        case .helperNotBundled:
            "Privileged helper not found in app bundle. Please rebuild and run the packaged app."
        case .helperRequiresInstallToApplications:
            "Privileged helper can only be installed from /Applications. " +
                "Move ClashBar.app to /Applications and reopen it."
        case .helperNotRegistered:
            "Privileged helper is not installed."
        case .helperStartTimedOut:
            "Privileged helper did not start. " +
                "Allow it in System Settings > General > Login Items if macOS asks, then try again."
        case .helperAuthorizationCancelled:
            "Administrator authorization was cancelled."
        case let .helperInstallFailed(message):
            "Failed to install privileged helper: \(message)"
        case let .helperConnectionFailed(message):
            "Failed to connect privileged helper: \(message)"
        case let .helperOperationFailed(message):
            "Privileged helper operation failed: \(message)"
        }
    }
}

private final class ContinuationBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<Value, Error>) {
        self.lock.lock()
        guard let continuation else {
            self.lock.unlock()
            return
        }
        self.continuation = nil
        self.lock.unlock()

        switch result {
        case let .success(value):
            continuation.resume(returning: value)
        case let .failure(error):
            continuation.resume(throwing: error)
        }
    }
}

final class SystemProxyService: Sendable {
    private struct AppliedTarget: Codable {
        let host: String
        let httpPort: Int
        let httpsPort: Int
        let socksPort: Int
        let isLocal: Bool
    }

    private let appliedTargetKey = "clashbar.system_proxy.applied_target"
    @MainActor private var lastMutation: Task<Bool, Error>?
    @MainActor private var isTerminating = false
    private let helperResponseTimeoutNanoseconds: UInt64 = 4_000_000_000
    private let helperLaunchRetryDelayNanoseconds: UInt64 = 250_000_000
    private let helperLaunchRetryAttempts = 4

    @MainActor
    func enable(host: String, ports: SystemProxyPorts, isLocal: Bool) async throws {
        guard !self.isTerminating else { throw CancellationError() }
        try self.validateHost(host)
        let resolvedPorts = try self.validateAndResolvePorts(ports, requiresEnabledPort: true)
        let target = AppliedTarget(
            host: host, httpPort: resolvedPorts.httpPort, httpsPort: resolvedPorts.httpsPort,
            socksPort: resolvedPorts.socksPort, isLocal: isLocal)
        let record = try JSONEncoder().encode(target)
        _ = try await self.serializeMutation {
            try await self.ensureHelperReadyForUse(installIfNeeded: true)
            guard !self.isTerminating else { throw CancellationError() }
            try await self.invokeMutation { @Sendable helper, completion in
                helper.setSystemProxy(
                    host: host,
                    httpPort: resolvedPorts.httpPort,
                    httpsPort: resolvedPorts.httpsPort,
                    socksPort: resolvedPorts.socksPort,
                    completion: completion)
            }
            UserDefaults.standard.set(record, forKey: self.appliedTargetKey)
            return true
        }
    }

    /// 用户主动关闭时照旧清除全部代理、不判断归属：界面已经显示关闭，就不能留下代理。
    @MainActor
    func disable() async throws {
        _ = try await self.serializeMutation {
            try await self.ensureHelperReadyForUse(installIfNeeded: true)
            try await self.invokeMutation { @Sendable helper, completion in
                helper.clearSystemProxy(completion: completion)
            }
            UserDefaults.standard.removeObject(forKey: self.appliedTargetKey)
            return true
        }
    }

    @MainActor
    func clearOwnedProxy(localOnly: Bool = false, terminating: Bool = false) async throws -> Bool {
        if terminating { self.isTerminating = true }
        return try await self.serializeMutation {
            guard let data = UserDefaults.standard.data(forKey: self.appliedTargetKey),
                  let target = try? JSONDecoder().decode(AppliedTarget.self, from: data),
                  !localOnly || target.isLocal
            else { return false }

            try await self.ensureHelperReadyForUse(installIfNeeded: false)
            let cleared: Bool = try await self.invokeHelperOnce(timeout: .seconds(2)) { @Sendable helper, completion in
                // 只看当前生效的代理是否仍指向 ClashBar 记下的地址。不能要求每个网络服务都一致：
                // 新插网卡或用户改过某个服务后会被误判成别人的代理，留下指向已停内核的代理导致断网。
                helper.getSystemProxyActiveTarget { success, host, port, message in
                    let isOwned = host?.trimmingCharacters(in: .whitespacesAndNewlines)
                        .caseInsensitiveCompare(target.host) == .orderedSame
                        && port > 0
                        && [target.httpPort, target.httpsPort, target.socksPort].contains(port)
                    guard success, isOwned else {
                        completion(Self.mapHelperResult(success: success, message: message, value: false))
                        return
                    }
                    helper.clearSystemProxy { success, message in
                        completion(Self.mapHelperResult(success: success, message: message, value: true))
                    }
                }
            }
            UserDefaults.standard.removeObject(forKey: self.appliedTargetKey)
            return cleared
        }
    }

    @MainActor
    private func serializeMutation(_ operation: @escaping @MainActor () async throws -> Bool) async throws -> Bool {
        // 等上一次写入确认后再检查归属，避免清理请求越过正在切换的代理。
        let previous = self.lastMutation
        let task = Task {
            _ = await previous?.result
            return try await operation()
        }
        self.lastMutation = task
        return try await task.value
    }

    func isEnabled() async throws -> Bool {
        try await self.ensureHelperReadyForUse(installIfNeeded: false)
        return try await self.invokeStateQuery()
    }

    func readActiveDisplay() async throws -> String? {
        try await self.ensureHelperReadyForUse(installIfNeeded: false)
        guard let target = try await self.invokeActiveTargetQuery() else {
            return nil
        }
        return self.formatProxyDisplay(host: target.host, port: target.port)
    }

    func readExceptionsList() async throws -> [String] {
        try await self.ensureHelperReadyForUse(installIfNeeded: false)
        return try await self.invokeExceptionsQuery()
    }

    func setExceptionsList(_ exceptions: [String]) async throws {
        try await self.ensureHelperReadyForUse(installIfNeeded: true)
        let serialized = self.serializeExceptions(exceptions)
        try await self.invokeMutation { helper, completion in
            helper.setSystemProxyExceptions(serializedExceptions: serialized, completion: completion)
        }
    }

    func readHelperHealthSnapshot() async -> SystemProxyHelperHealthSnapshot {
        var processRunning = (try? self.isHelperProcessRunning()) ?? false
        guard ProxyHelperInstaller.installedHelperIsCurrent() else {
            var error: Error = SystemProxyServiceError.helperNotRegistered
            do {
                try self.validateHelperEnvironment()
            } catch let environmentError {
                error = environmentError
            }
            return self.healthSnapshot(helperInstalled: false, processRunning: processRunning, error: error)
        }

        if !processRunning {
            processRunning = await (try? self.triggerHelperDemandLaunchAndWait()) ?? false
        }
        return self.healthSnapshot(
            helperInstalled: true,
            processRunning: processRunning,
            error: processRunning ? nil : SystemProxyServiceError.helperStartTimedOut)
    }

    func isConfigured(host: String, ports: SystemProxyPorts) async throws -> Bool {
        try self.validateHost(host)
        let resolvedPorts = try self.validateAndResolvePorts(ports, requiresEnabledPort: true)
        try await self.ensureHelperReadyForUse(installIfNeeded: false)
        return try await self.invokeBooleanQuery { helper, completion in
            helper.isSystemProxyConfigured(
                host: host,
                httpPort: resolvedPorts.httpPort,
                httpsPort: resolvedPorts.httpsPort,
                socksPort: resolvedPorts.socksPort,
                completion: completion)
        }
    }

    private func validateHost(_ host: String) throws {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            throw SystemProxyServiceError.invalidHost
        }
    }

    private func validateAndResolvePorts(
        _ ports: SystemProxyPorts,
        requiresEnabledPort: Bool) throws -> (httpPort: Int, httpsPort: Int, socksPort: Int)
    {
        let httpPort = try self.normalizePort(ports.httpPort)
        let httpsPort = try self.normalizePort(ports.httpsPort)
        let socksPort = try self.normalizePort(ports.socksPort)

        if requiresEnabledPort, httpPort == 0, httpsPort == 0, socksPort == 0 {
            throw SystemProxyServiceError.invalidPort
        }

        return (httpPort: httpPort, httpsPort: httpsPort, socksPort: socksPort)
    }

    private func normalizePort(_ value: Int?) throws -> Int {
        guard let value else { return 0 }
        guard (1...65535).contains(value) else {
            throw SystemProxyServiceError.invalidPort
        }
        return value
    }

    private func validateHelperEnvironment() throws {
        guard self.isHelperBundledInMainApp() else {
            throw SystemProxyServiceError.helperNotBundled
        }
        guard self.isRunningFromApplicationsDirectory() else {
            throw SystemProxyServiceError.helperRequiresInstallToApplications
        }
        try self.validateHelperSigningRequirements()
    }

    private func ensureHelperReadyForUse(installIfNeeded: Bool) async throws {
        if ProxyHelperInstaller.installedHelperIsCurrent() {
            return
        }
        guard installIfNeeded else {
            throw SystemProxyServiceError.helperNotRegistered
        }

        try self.validateHelperEnvironment()
        try await ProxyHelperInstaller.installBundledHelper()
        guard ProxyHelperInstaller.installedHelperIsCurrent() else {
            throw SystemProxyServiceError.helperInstallFailed("Helper version was not recorded.")
        }
        if try await self.triggerHelperDemandLaunchAndWait() {
            return
        }
        throw SystemProxyServiceError.helperStartTimedOut
    }

    private func healthSnapshot(
        helperInstalled: Bool,
        processRunning: Bool,
        error: Error?) -> SystemProxyHelperHealthSnapshot
    {
        SystemProxyHelperHealthSnapshot(
            helperInstalled: helperInstalled,
            processRunning: processRunning,
            failureReason: error.map { self.helperFailureReason(for: $0) },
            rawMessage: error.map { self.helperFailureMessage($0) })
    }

    private func helperFailureReason(for error: Error) -> SystemProxyHelperFailureReason {
        guard let serviceError = error as? SystemProxyServiceError else {
            return .unknown
        }

        switch serviceError {
        case .helperNotBundled:
            return .helperNotBundled
        case .helperRequiresInstallToApplications:
            return .appNotInApplications
        case .helperNotRegistered:
            return .helperNotRegistered
        case .helperStartTimedOut:
            return .helperStartTimedOut
        case .helperAuthorizationCancelled:
            return .helperAuthorizationCancelled
        case .helperInstallFailed:
            return .helperInstallFailed
        case .helperConnectionFailed:
            return .helperConnectionFailed
        case .helperOperationFailed:
            return .helperOperationFailed
        case .invalidHost, .invalidPort:
            return .unknown
        }
    }

    private func isHelperBundledInMainApp() -> Bool {
        let bundleURL = Bundle.main.bundleURL
        return [ProxyHelperConstants.helperBundlePlist, ProxyHelperConstants.helperBundleProgram].allSatisfy {
            FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent($0).path)
        }
    }

    private func isRunningFromApplicationsDirectory() -> Bool {
        let bundlePath = Bundle.main.bundleURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        return bundlePath.hasPrefix("/Applications/") && bundlePath.hasSuffix(".app")
    }

    private func triggerHelperDemandLaunchAndWait() async throws -> Bool {
        do {
            try await self.invokeHelperPing()
        } catch {
            guard self.isHelperConnectionFailure(error) else {
                throw error
            }
        }

        for attempt in 0..<self.helperLaunchRetryAttempts {
            if try self.isHelperProcessRunning() {
                return true
            }
            if attempt < self.helperLaunchRetryAttempts - 1 {
                try await Task.sleep(nanoseconds: self.helperLaunchRetryDelayNanoseconds)
            }
        }

        return false
    }

    private func invokeHelperPing() async throws {
        try await self.invokeHelperOnce { helper, completion in
            helper.ping { success, message in
                completion(Self.mapHelperResult(success: success, message: message, value: ()))
            }
        }
    }

    private static func mapHelperResult<Value>(
        success: Bool,
        message: String?,
        value: @autoclosure () -> Value) -> Result<Value, Error>
    {
        if success {
            return .success(value())
        }
        return .failure(SystemProxyServiceError.helperOperationFailed(message ?? "Unknown helper error."))
    }

    private func isHelperProcessRunning() throws -> Bool {
        let result = try self.runProcessSynchronously(
            executable: "/usr/bin/pgrep",
            arguments: ["-x", ProxyHelperConstants.machServiceName])
        switch result.exitCode {
        case 0:
            return true
        case 1:
            return false
        default:
            throw SystemProxyServiceError.helperOperationFailed(result.combinedOutput)
        }
    }

    private func invokeStateQuery() async throws -> Bool {
        try await self.invokeBooleanQuery { helper, completion in
            helper.getSystemProxyState(completion: completion)
        }
    }

    private func invokeMutation(
        _ invoke: @escaping (ProxyHelperProtocol, @escaping (Bool, String?) -> Void) -> Void) async throws
    {
        try await self.invokeHelper { helper, completion in
            invoke(helper) { success, message in
                completion(Self.mapHelperResult(success: success, message: message, value: ()))
            }
        }
    }

    private func invokeBooleanQuery(
        _ invoke: @escaping (ProxyHelperProtocol, @escaping (Bool, Bool, String?) -> Void) -> Void) async throws
        -> Bool
    {
        try await self.invokeHelper { helper, completion in
            invoke(helper) { success, boolValue, message in
                completion(Self.mapHelperResult(success: success, message: message, value: boolValue))
            }
        }
    }

    private func invokeActiveTargetQuery() async throws -> (host: String, port: Int)? {
        try await self.invokeHelper { helper, completion in
            helper.getSystemProxyActiveTarget { success, host, port, message in
                let target: (host: String, port: Int)? = if let host,
                                                            !host.trimmingCharacters(in: .whitespacesAndNewlines)
                                                                .isEmpty, port > 0
                {
                    (host: host, port: port)
                } else {
                    nil
                }
                completion(Self.mapHelperResult(success: success, message: message, value: target))
            }
        }
    }

    private func invokeExceptionsQuery() async throws -> [String] {
        try await self.invokeHelper { helper, completion in
            helper.getSystemProxyExceptions { success, serialized, message in
                completion(Self.mapHelperResult(
                    success: success,
                    message: message,
                    value: self.deserializeExceptions(serialized)))
            }
        }
    }

    private func formatProxyDisplay(host: String, port: Int) -> String {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHost.contains(":"), !trimmedHost.hasPrefix("[") {
            return "[\(trimmedHost)]:\(port)"
        }
        return "\(trimmedHost):\(port)"
    }

    private func serializeExceptions(_ exceptions: [String]) -> String {
        exceptions.joined(separator: "\n")
    }

    private func deserializeExceptions(_ serialized: String?) -> [String] {
        guard let serialized else { return [] }

        var result: [String] = []
        var seen: Set<String> = []

        for value in serialized.components(separatedBy: .newlines) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(trimmed)
        }

        return result
    }

    private func helperFailureMessage(_ error: Error) -> String {
        if let serviceError = error as? SystemProxyServiceError {
            return serviceError.localizedDescription
        }
        return error.localizedDescription
    }

    private func isHelperConnectionFailure(_ error: Error) -> Bool {
        if let serviceError = error as? SystemProxyServiceError,
           case .helperConnectionFailed = serviceError
        {
            return true
        }
        return false
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String

        var combinedOutput: String {
            [self.stderr, self.stdout]
                .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown command error."
        }
    }

    private func runProcessSynchronously(executable: String, arguments: [String]) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw SystemProxyServiceError.helperOperationFailed(error.localizedDescription)
        }

        let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return ProcessResult(exitCode: process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    private func invokeHelper<Value: Sendable>(
        _ invoke: @escaping (ProxyHelperProtocol, @escaping (Result<Value, Error>) -> Void) -> Void) async throws
        -> Value
    {
        do {
            return try await self.invokeHelperOnce(invoke)
        } catch {
            guard self.isHelperConnectionFailure(error) else { throw error }
            _ = try? await self.triggerHelperDemandLaunchAndWait()
            return try await self.invokeHelperOnce(invoke)
        }
    }

    private func invokeHelperOnce<Value: Sendable>(
        timeout: DispatchTimeInterval? = nil,
        _ invoke: @escaping (ProxyHelperProtocol, @escaping (Result<Value, Error>) -> Void) -> Void) async throws
        -> Value
    {
        try await withCheckedThrowingContinuation { continuation in
            let connection = self.makeConnection()
            let box = ContinuationBox<Value>(continuation)
            let timeoutWorkItem = DispatchWorkItem {
                connection.invalidate()
                box.resume(
                    with: .failure(
                        SystemProxyServiceError.helperConnectionFailed("Helper response timed out.")))
            }
            let timeoutInterval = timeout ?? .nanoseconds(Int(self.helperResponseTimeoutNanoseconds))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + timeoutInterval,
                execute: timeoutWorkItem)

            guard let helper = connection.remoteObjectProxyWithErrorHandler({ error in
                timeoutWorkItem.cancel()
                connection.invalidate()
                box.resume(with: .failure(SystemProxyServiceError.helperConnectionFailed(error.localizedDescription)))
            }) as? ProxyHelperProtocol else {
                timeoutWorkItem.cancel()
                connection.invalidate()
                box.resume(
                    with: .failure(
                        SystemProxyServiceError.helperConnectionFailed("Unable to create XPC proxy.")))
                return
            }

            invoke(helper) { result in
                timeoutWorkItem.cancel()
                defer { connection.invalidate() }
                box.resume(with: result)
            }
        }
    }

    private func makeConnection() -> NSXPCConnection {
        let connection = NSXPCConnection(
            machServiceName: ProxyHelperConstants.machServiceName,
            options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: ProxyHelperProtocol.self)
        if let team = self.signingTeamIdentifier(at: Bundle.main.bundleURL) {
            connection.setCodeSigningRequirement(
                "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"")
        }
        connection.activate()
        return connection
    }

    private func validateHelperSigningRequirements() throws {
        let helperURL = Bundle.main.bundleURL.appendingPathComponent(ProxyHelperConstants.helperBundleProgram)
        let appTeam = self.signingTeamIdentifier(at: Bundle.main.bundleURL)
        let helperTeam = self.signingTeamIdentifier(at: helperURL)
        guard appTeam == helperTeam else {
            throw SystemProxyServiceError.helperInstallFailed(
                "App and helper Team ID mismatch (\(appTeam ?? "none") != \(helperTeam ?? "none")).")
        }
    }

    private func signingTeamIdentifier(at url: URL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode
        else { return nil }

        var info: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &info) == errSecSuccess,
            let dict = info as? [String: Any]
        else { return nil }

        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
