import Foundation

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

        public init(status: Int32, stderr: String, timedOut: Bool = false) {
            self.status = status
            self.stderr = stderr
            self.timedOut = timedOut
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
                           stderrTailLimit: Int = defaultStderrTailLimit) throws -> Result {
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
        return Result(status: proc.terminationStatus, stderr: text, timedOut: timer.didTimeout)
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
