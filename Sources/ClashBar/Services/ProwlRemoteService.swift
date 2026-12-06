import AppKit
import Foundation

@MainActor
final class ProwlRemoteService: ObservableObject {
    enum State: Equatable {
        /// 功能已关闭。
        case disabled
        /// 等待本机服务或组网连接。
        case starting
        /// 节点尚未登录，链接由控制面返回。
        case needsLogin(URL?)
        /// 节点等待组网管理员批准。
        case needsApproval
        /// 已连入组网，等待 Prowl 开始监听。
        case waitingForProwl
        /// 另一个程序正在使用本机目标端口。
        case portInUse
        /// Prowl 正在监听且转发已配置。
        case ready
        /// 启动、查询或配置失败。
        case error(String)
    }

    @Published private(set) var enabled: Bool
    @Published private(set) var port: UInt16
    @Published private(set) var state: State = .disabled
    @Published private(set) var address: String?
    @Published private(set) var showDNSHint = false

    private let tools: ProwlRemoteProcess
    private let defaults: UserDefaults
    private var worker: Task<Void, Never>?
    private var forwarder: Process?
    private var forwardingPort: UInt16?
    private var loginRequest: Process?
    private var lastLoginAttempt = Date.distantPast
    private var disconnectedSince: Date?

    init(directory: URL, defaults: UserDefaults = .standard) {
        self.tools = ProwlRemoteProcess(directory: directory, binary: Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/HelperTools/tailscaled"))
        self.defaults = defaults
        enabled = defaults.bool(forKey: "clashbar.prowl.enabled")
        port = UInt16(exactly: defaults.integer(forKey: "clashbar.prowl.port")).flatMap { $0 > 0 ? $0 : nil } ?? 7880
    }

    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        defaults.set(value, forKey: "clashbar.prowl.enabled")
        start()
    }

    func setPort(_ value: UInt16) {
        guard value > 0, port != value else { return }
        port = value
        defaults.set(Int(value), forKey: "clashbar.prowl.port")
        if enabled {
            if let forwarder, forwarder.isRunning { forwarder.terminate() }
            if address != nil { state = .starting }
        }
    }

    func start() {
        let previous = worker
        previous?.cancel()
        state = enabled ? .starting : .disabled
        address = nil
        showDNSHint = false
        worker = Task {
            // 快速开关也要等上一轮完全退出，避免两个进程共用同一份状态。
            await previous?.value
            guard !Task.isCancelled, enabled else { return }
            await supervise()
        }
    }

    func shutdown() async {
        worker?.cancel()
        await worker?.value
        worker = nil
    }

    private func supervise() async {
        guard FileManager.default.isExecutableFile(atPath: tools.binary.path) else {
            state = .error("prowl.error.missing")
            return
        }
        var backoff = 1
        while !Task.isCancelled {
            let started = Date()
            disconnectedSince = started
            lastLoginAttempt = .distantPast
            do {
                let (daemon, parent) = try tools.startDaemon()
                await monitor(daemon)
                await stopForwarding()
                await ProwlRemoteProcess.stop(loginRequest)
                loginRequest = nil
                await ProwlRemoteProcess.stop(daemon)
                try? parent.fileHandleForWriting.close()
                if !Task.isCancelled { state = .error("prowl.error.daemon") }
            } catch {
                if !Task.isCancelled {
                    state = .error((error as? POSIXError)?.code == .EAGAIN ? "prowl.error.locked" : "prowl.error.directory")
                }
            }
            guard !Task.isCancelled else { return }
            address = nil
            showDNSHint = false
            if Date().timeIntervalSince(started) > 60 { backoff = 1 }
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 30)
        }
    }

    private struct Status: Decodable {
        let BackendState: String
        let AuthURL: String?
        let TailscaleIPs: [String]?
    }

    private func monitor(_ daemon: Process) async {
        var firstPoll = true
        while daemon.isRunning, !Task.isCancelled {
            let observedPort = port
            do {
                // 守护进程先创建 socket，再提供 LocalAPI。
                let (code, data) = try await ProwlRemoteProcess.output(tools.cli(["status", "--json", "--peers=false"]))
                try Task.checkCancellation()
                guard code == 0 else { throw CocoaError(.fileReadUnknown) }
                let status = try JSONDecoder().decode(Status.self, from: data)
                try await refresh(status)
            } catch {
                guard !Task.isCancelled else { break }
                address = nil
                if !firstPoll { state = .error("prowl.error.status") }
                await stopForwarding()
            }
            firstPoll = false
            guard !Task.isCancelled else { break }
            let delay: Int = switch state {
            case .ready, .waitingForProwl, .portInUse: 15
            case .needsLogin(.some), .needsApproval: 10
            default: 3
            }
            for _ in 0..<delay {
                guard daemon.isRunning, !Task.isCancelled, observedPort == port else { break }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func refresh(_ status: Status) async throws {
        if status.BackendState == "Running", let ip = status.TailscaleIPs?.first(where: { $0.hasPrefix("100.") }) {
            disconnectedSince = nil
            showDNSHint = false
            address = ip
            try await refreshForwarding()
            return
        }
        await stopForwarding()
        try Task.checkCancellation()
        address = nil
        var waitingForControl = true
        switch status.BackendState {
        case "NeedsLogin", "Stopped", "NoState":
            let url = status.AuthURL.flatMap(URL.init(string:)).flatMap {
                $0.scheme == "https" && $0.host == "login.tailscale.com" ? $0 : nil
            }
            state = status.BackendState == "NeedsLogin" || url != nil ? .needsLogin(url) : .starting
            waitingForControl = url == nil
            if url == nil, loginRequest?.isRunning != true, Date().timeIntervalSince(lastLoginAttempt) > 10 {
                let up = tools.cli(["up", "--hostname=clashbar-prowl", "--accept-dns=false", "--accept-routes=false", "--timeout=30s"])
                lastLoginAttempt = Date()
                try up.run()
                loginRequest = up
            }
        case "NeedsMachineAuth":
            state = .needsApproval
            waitingForControl = false
        default:
            state = .starting
        }
        if waitingForControl {
            let since = disconnectedSince ?? Date()
            disconnectedSince = since
            showDNSHint = Date().timeIntervalSince(since) >= 30
        } else {
            disconnectedSince = nil
            showDNSHint = false
        }
    }

    private func refreshForwarding() async throws {
        let requestedPort = port
        let listener = Process()
        listener.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        listener.arguments = ["-nP", "-a", "-i4TCP:\(port)", "-sTCP:LISTEN", "-Fpn"]
        // 只查监听表。主动连端口再断开会消耗 Prowl 的配对失败额度。
        let (code, output) = try await ProwlRemoteProcess.output(listener)
        try Task.checkCancellation()
        guard requestedPort == port else { return }
        guard code == 0 || code == 1 else { throw CocoaError(.fileReadUnknown) }
        var owner: pid_t?
        var owners = Set<pid_t>()
        for line in String(decoding: output, as: UTF8.self).split(separator: "\n") {
            if line.first == "p" { owner = pid_t(line.dropFirst()) }
            if let owner, line == "n127.0.0.1:\(port)" || line == "n*:\(port)" { owners.insert(owner) }
        }
        guard !owners.isEmpty, owners.allSatisfy({ NSRunningApplication(processIdentifier: $0)?.bundleIdentifier == "com.onevcat.prowl" }) else {
            await stopForwarding()
            try Task.checkCancellation()
            guard requestedPort == port else { return }
            state = owners.isEmpty ? .waitingForProwl : .portInUse
            return
        }

        let needsForwarder = forwarder?.isRunning != true || forwardingPort != port
        if needsForwarder {
            await stopForwarding()
            try Task.checkCancellation()
            guard requestedPort == port else { return }
            // 前台规则随 CLI 的会话消失，重启时不会先恢复旧端口上的转发。
            let serve = tools.cli(["serve", "--tcp=\(port)", "tcp://127.0.0.1:\(port)"])
            try serve.run()
            forwarder = serve
            forwardingPort = port
            try await Task.sleep(for: .milliseconds(300))
        }
        let (result, data) = try await ProwlRemoteProcess.output(tools.cli(["serve", "status", "--json"]))
        try Task.checkCancellation()
        guard requestedPort == port else { return }
        let config = try? JSONDecoder().decode(ServeConfig.self, from: data)
        let target = "127.0.0.1:\(port)"
        let active = config?.Foreground?.values.contains { $0.TCP?[String(port)]?.TCPForward == target } == true
        if result == 0, active, forwarder?.isRunning == true {
            state = .ready
        } else if needsForwarder, forwarder?.isRunning == true {
            state = .starting
        } else {
            await stopForwarding()
            try Task.checkCancellation()
            if requestedPort == port { state = .error("prowl.error.serve") }
        }
    }

    private struct ServeConfig: Decodable {
        struct Session: Decodable {
            struct Forward: Decodable { let TCPForward: String? }
            let TCP: [String: Forward]?
        }

        let Foreground: [String: Session]?
    }

    private func stopForwarding() async {
        await ProwlRemoteProcess.stop(forwarder)
        forwarder = nil
        forwardingPort = nil
    }
}
