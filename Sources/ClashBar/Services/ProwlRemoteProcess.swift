import Darwin
import Foundation

struct ProwlRemoteProcess: Sendable {
    let directory: URL
    private let originalBinary: URL
    private let binaryBookmark: Data?

    init(directory: URL, binary: URL) {
        self.directory = directory
        originalBinary = binary
        binaryBookmark = try? binary.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    var binary: URL {
        guard !FileManager.default.isExecutableFile(atPath: originalBinary.path), let binaryBookmark else { return originalBinary }
        // Finder 移动正在运行的 App 后，仍从同一个工具文件启动 CLI。
        var stale = false
        return (try? URL(resolvingBookmarkData: binaryBookmark, options: [.withoutUI, .withoutMounting],
                         relativeTo: nil, bookmarkDataIsStale: &stale)) ?? originalBinary
    }

    func startDaemon() throws -> (Process, Pipe) {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(dirFD) }
        guard fchmod(dirFD, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        let fd = openat(dirFD, "daemon.lock", O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? lock.close() }
        let parent = Pipe()
        let process = Process()
        process.currentDirectoryURL = directory
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // 把父进程管道和独占锁交给 daemon。App 崩溃时管道关闭，旧进程退出后才释放锁。
        process.arguments = ["-c", #"exec 3<&0 4>&1 </dev/null >/dev/null; exec "$@""#, "clashbar", binary.path,
                             "--tun=userspace-networking", "--statedir", directory.path,
                             "--socket", "tailscaled.sock", "--no-logs-no-support"]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TS_PARENT_DEATH_FD": "3", "TS_LOGS_DIR": directory.path]
        process.standardInput = parent
        process.standardOutput = lock
        process.standardError = FileHandle.nullDevice
        try process.run()
        return (process, parent)
    }

    func cli(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = binary
        process.currentDirectoryURL = directory
        process.arguments = ["--socket", "tailscaled.sock"] + arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TS_BE_CLI": "1", "TS_LOGS_DIR": directory.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    // CLI 可能等待本机 socket；持续读取输出避免管道塞满，同时给异常调用设上限。
    static func output(_ process: Process, timeout: TimeInterval = 5) async throws -> (Int32, Data) {
        try await Task.detached {
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = DispatchWorkItem {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
            defer { deadline.cancel() }
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus, data)
        }.value
    }

    static func stop(_ process: Process?) async {
        guard let process, process.isRunning else { return }
        await Task.detached {
            guard process.isRunning else { return }
            process.terminate()
            for _ in 0..<40 {
                guard process.isRunning else { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }.value
    }
}
