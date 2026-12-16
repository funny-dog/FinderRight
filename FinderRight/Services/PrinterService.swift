import Foundation
import AppKit
import ApplicationServices
import FinderRightKit

/// 本机已安装打印机信息
struct PrinterInfo: Identifiable, Equatable {
    /// CUPS 队列 ID（传给 `lpr -P`）
    let id: String
    /// 用户可见显示名称
    let name: String
    /// 是否系统默认打印机
    let isDefault: Bool
    /// 打印机队列是否处于停止/暂停状态
    let isStopped: Bool
}

/// 监测本机打印机可用状态并同步到 `SharedConfig.hasAvailablePrinters`。
///
/// 沙箱化的 `FinderRightSync` 扩展不具备打印权限，也不应在右键菜单主线程枚举打印机；
/// 主 App 通过 CorePrinting 枚举并监听 `/etc/cups` 目录变化，使扩展可零阻塞判断「只在允许打印时出现」。
final class PrinterService: ObservableObject {
    static let shared = PrinterService()

    @Published private(set) var printers: [PrinterInfo] = []

    var hasAvailablePrinters: Bool { !printers.isEmpty }

    private let config: SharedConfig
    private let queue = DispatchQueue(label: "com.finderright.app.printers", qos: .utility)
    private var cupsWatchSource: DispatchSourceFileSystemObject?
    private var cupsWatchFD: Int32 = -1
    private var pendingRefresh: DispatchWorkItem?

    init(config: SharedConfig = .shared) {
        self.config = config
    }

    deinit {
        stopWatchingCUPS()
    }

    func start() {
        refresh()
        startWatchingCUPS()
    }

    func refresh(completion: (([PrinterInfo]) -> Void)? = nil) {
        queue.async { [weak self] in
            let list = Self.queryPrinters()
            guard let self else {
                DispatchQueue.main.async { completion?(list) }
                return
            }
            let hadPrinters = self.config.hasAvailablePrinters
            let hasNow = !list.isEmpty
            self.config.hasAvailablePrinters = hasNow
            DispatchQueue.main.async {
                if self.printers != list {
                    self.printers = list
                }
                if hadPrinters != hasNow {
                    FinderShortcutInterceptor.shared.refresh()
                }
                completion?(list)
            }
        }
    }

    /// 同步通过 CorePrinting 查询本机打印机列表（零子进程、不受终端语言本地化影响）。
    /// 默认打印机排在首位，其余按名称不区分大小写排序。
    static func queryPrinters() -> [PrinterInfo] {
        var unmanagedList: Unmanaged<CFArray>?
        let status = PMServerCreatePrinterList(nil, &unmanagedList)
        guard status == noErr, let cfArray = unmanagedList?.takeRetainedValue() else {
            return []
        }
        let count = CFArrayGetCount(cfArray)
        var result: [PrinterInfo] = []
        result.reserveCapacity(count)

        for index in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(cfArray, index) else { continue }
            let printer = OpaquePointer(raw)
            let id = (PMPrinterGetID(printer) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !id.isEmpty else { continue }
            let name = (PMPrinterGetName(printer) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (name?.isEmpty == false ? name! : id)
            let isDefault = PMPrinterIsDefault(printer)
            var state: PMPrinterState = 0
            PMPrinterGetState(printer, &state)
            let isStopped = (state == PMPrinterState(kPMPrinterStopped))
            result.append(PrinterInfo(id: id, name: displayName, isDefault: isDefault, isStopped: isStopped))
        }

        return result.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// 读取指定打印机的实际硬件/驱动能力（纸张列表、是否支持彩色、是否支持双面）。
    /// 通过 CUPS `lpoptions -p <id> -l` 查询本地 PPD 缓存；超时或失败时安全回退 `.unknown`。
    static func queryCapabilities(for printerID: String, timeout: TimeInterval = 2.0) -> PrinterCapabilities {
        let trimmed = printerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { return .unknown }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/lpoptions")
        proc.arguments = ["-p", trimmed, "-l"]
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        let outPipe = Pipe()
        proc.standardOutput = outPipe

        do {
            try proc.run()
        } catch {
            return .unknown
        }

        let watchdog = DispatchWorkItem { [weak proc] in
            guard let proc, proc.isRunning else { return }
            proc.terminate()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        watchdog.cancel()

        guard proc.terminationStatus == 0 else { return .unknown }
        let output = String(decoding: data, as: UTF8.self)
        return PrinterCapabilities.parse(lpoptionsOutput: output)
    }

    // MARK: - 监听 /etc/cups 变化

    private func startWatchingCUPS() {
        queue.async { [weak self] in
            guard let self, self.cupsWatchSource == nil else { return }
            let fd = open("/etc/cups", O_EVTONLY)
            guard fd >= 0 else { return }
            self.cupsWatchFD = fd
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .extend],
                queue: self.queue
            )
            source.setEventHandler { [weak self] in
                self?.scheduleDebouncedRefresh()
            }
            source.setCancelHandler { [weak self] in
                guard let self else { return }
                if self.cupsWatchFD >= 0 {
                    close(self.cupsWatchFD)
                    self.cupsWatchFD = -1
                }
            }
            self.cupsWatchSource = source
            source.resume()
        }
    }

    private func stopWatchingCUPS() {
        pendingRefresh?.cancel()
        pendingRefresh = nil
        cupsWatchSource?.cancel()
        cupsWatchSource = nil
    }

    private func scheduleDebouncedRefresh() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.refresh()
        }
        pendingRefresh = work
        queue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }
}
