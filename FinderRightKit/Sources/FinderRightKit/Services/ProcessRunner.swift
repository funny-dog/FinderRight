import Foundation

/// 线程安全的子进程取消令牌：支持在启动前或运行中途任意线程触发取消，
/// 立即向绑定进程发送 SIGTERM，并在宽限期后升级为 SIGKILL。
public final class ProcessCancellationToken {
    private let lock = NSLock()
    private var cancelled = false
    private weak var process: Process?
    private var killWorkItem: DispatchWorkItem?
    private let killGraceInterval: TimeInterval

    public init(killGraceInterval: TimeInterval = 0.5) {
        self.killGraceInterval = killGraceInterval
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// 请求取消：若已绑定正在运行的子进程则立即终止；若尚未绑定，绑定瞬间会立即终止或跳过启动。
    public func cancel() {
        let procToTerminate: Process?
        lock.lock()
        let alreadyCancelled = cancelled
        cancelled = true
        procToTerminate = process
        lock.unlock()

        if !alreadyCancelled, let proc = procToTerminate {
            terminateProcess(proc)
        }
    }

    @discardableResult
    func attach(_ proc: Process) -> Bool {
        lock.lock()
        process = proc
        let shouldTerminate = cancelled
        lock.unlock()
        if shouldTerminate {
            terminateProcess(proc)
            return false
        }
        return true
    }

    func detach(_ proc: Process) {
        lock.lock()
        if process === proc {
            process = nil
        }
        let pendingKill = killWorkItem
        killWorkItem = nil
        lock.unlock()
        pendingKill?.cancel()
    }

    private func terminateProcess(_ proc: Process) {
        let pid = proc.processIdentifier
        guard pid > 0, proc.isRunning else { return }
        proc.terminate()
        let killWork = DispatchWorkItem { [weak proc] in
            guard let proc, proc.isRunning else { return }
            _ = kill(pid, SIGKILL)
        }
        let shouldSchedule: Bool
        lock.lock()
        if process === proc && proc.isRunning {
            killWorkItem?.cancel()
            killWorkItem = killWork
            shouldSchedule = true
        } else {
            shouldSchedule = false
        }
        lock.unlock()
        if shouldSchedule {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + killGraceInterval, execute: killWork)
        }
    }
}

/// 同步执行子进程并收集 stderr 的统一入口。
///
/// 必须**先把 stderr 读到 EOF 再 waitUntilExit**：管道内核缓冲约 64KB，子进程 stderr 写满后会阻塞在
/// write 上等人读，而父进程若先 wait 则在等子进程退出——双方互等，永久死锁。解压 Linux rootfs /
/// Docker 镜像层这类 tar 时，每个设备节点都会打印一行错误，很容易超过 64KB。
///
/// stdout 只接受 FileHandle（默认丢弃到 /dev/null）：若传入 Pipe 而无人读取，会以同样方式死锁。
/// stdin 固定接 /dev/null：bsdtar 遇到加密包且没有 --passphrase 时会反复提示「Enter passphrase」等输入，
/// 继承到可读的 stdin 就会一直挂起。
public enum ProcessRunner {

    /// stderr 只保留尾部这么多字节用于日志，避免异常输出撑爆内存
    public static let defaultStderrTailLimit = 64 * 1024

    public struct Result {
        public let status: Int32
        /// stderr 尾部（已去首尾空白）
        public let stderr: String
        public let timedOut: Bool
        public let cancelled: Bool

        public init(status: Int32, stderr: String, timedOut: Bool = false, cancelled: Bool = false) {
            self.status = status
            self.stderr = stderr
            self.timedOut = timedOut
            self.cancelled = cancelled
        }
    }

    public struct OutputResult {
        public let status: Int32
        public let stdout: String
        public let stderr: String
        public let timedOut: Bool
    }

    public static func run(executableURL: URL,
                           arguments: [String],
                           currentDirectoryURL: URL? = nil,
                           standardOutput: FileHandle? = nil,
                           environment: [String: String]? = nil,
                           timeout: TimeInterval? = nil,
                           stderrTailLimit: Int = defaultStderrTailLimit,
                           cancellationToken: ProcessCancellationToken? = nil) throws -> Result {
        if cancellationToken?.isCancelled == true {
            return Result(status: -1, stderr: "", timedOut: false, cancelled: true)
        }

        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        if let currentDirectoryURL { proc.currentDirectoryURL = currentDirectoryURL }
        if let environment { proc.environment = environment }
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = standardOutput ?? FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()

        cancellationToken?.attach(proc)
        defer { cancellationToken?.detach(proc) }

        let timer = TimeoutGuard(process: proc, timeout: timeout)
        defer { timer.cancel() }

        // 边读边丢弃旧数据：availableData 阻塞到有数据，子进程关闭 stderr（退出）时返回空
        let reader = errPipe.fileHandleForReading
        var tail = Data()
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            tail.append(chunk)
            if tail.count > stderrTailLimit {
                tail = Data(tail.suffix(stderrTailLimit))
            }
        }
        proc.waitUntilExit()

        let text = String(decoding: tail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let wasCancelled = cancellationToken?.isCancelled == true && proc.terminationStatus != 0
        return Result(status: proc.terminationStatus, stderr: text, timedOut: timer.didTimeout, cancelled: wasCancelled)
    }

    /// 同步执行短时子进程并采集 stdout（带可选超时与 SIGTERM→SIGKILL 升级）。
    public static func runCapturingStdout(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval? = nil,
        stdoutLimit: Int = 512 * 1024
    ) throws -> OutputResult {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        if let environment { proc.environment = environment }
        proc.standardInput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        try proc.run()

        let timer = TimeoutGuard(process: proc, timeout: timeout)
        defer { timer.cancel() }

        let reader = outPipe.fileHandleForReading
        var output = Data()
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            if output.count < stdoutLimit {
                let remaining = stdoutLimit - output.count
                output.append(chunk.prefix(remaining))
            }
        }
        proc.waitUntilExit()

        return OutputResult(
            status: proc.terminationStatus,
            stdout: String(decoding: output, as: UTF8.self),
            stderr: "",
            timedOut: timer.didTimeout
        )
    }

    private final class TimeoutGuard {
        private let lock = NSLock()
        private var timedOut = false
        private var terminateItem: DispatchWorkItem?
        private var killItem: DispatchWorkItem?

        var didTimeout: Bool {
            lock.lock()
            defer { lock.unlock() }
            return timedOut
        }

        init(process: Process, timeout: TimeInterval?) {
            guard let timeout, timeout > 0 else { return }
            let pid = process.processIdentifier
            let killWork = DispatchWorkItem { [weak process] in
                guard let process, process.isRunning else { return }
                _ = kill(pid, SIGKILL)
            }
            let termWork = DispatchWorkItem { [weak self, weak process] in
                guard let self, let process, process.isRunning else { return }
                self.lock.lock()
                self.timedOut = true
                let pendingKill = self.killItem
                self.lock.unlock()
                process.terminate()
                if let pendingKill {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: pendingKill)
                }
            }
            self.terminateItem = termWork
            self.killItem = killWork
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: termWork)
        }

        func cancel() {
            lock.lock()
            let term = terminateItem
            let kill = killItem
            terminateItem = nil
            killItem = nil
            lock.unlock()
            term?.cancel()
            kill?.cancel()
        }
    }
}
