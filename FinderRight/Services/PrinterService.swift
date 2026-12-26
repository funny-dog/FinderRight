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
    private let watchLock = NSLock()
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

        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        guard let result = try? ProcessRunner.runCapturingStdout(
            executableURL: URL(fileURLWithPath: "/usr/bin/lpoptions"),
            arguments: ["-p", trimmed, "-l"],
            environment: env,
            timeout: timeout
        ), !result.timedOut, result.status == 0 else {
            return .unknown
        }
        guard let printer = PMPrinterCreateFromPrinterID(trimmed as CFString) else {
            return PrinterCapabilities.parse(lpoptionsOutput: result.stdout)
        }
        defer { PMRelease(UnsafeRawPointer(printer)) }
        var names: [String: String] = [:]
        let metrics = paperMetrics(printer: printer, names: &names)
        var capabilities = PrinterCapabilities.parse(lpoptionsOutput: result.stdout, paperMetrics: metrics)
        capabilities.paperNames = capabilities.rawPaperTokens.compactMapValues { names[$0] }
        var descriptionURL: Unmanaged<CFURL>?
        if PMPrinterCopyDescriptionURL(printer, kPMPPDDescriptionType as CFString, &descriptionURL) == noErr,
           let url = descriptionURL?.takeRetainedValue() as URL?,
           let ppd = try? String(contentsOf: url, encoding: .utf8) {
            let chinese = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true
            capabilities.loadDriverDetails(ppd: ppd, language: chinese ? "zh_CN" : "en")
        }
        return capabilities
    }

    /// 一次遍历驱动的全部介质。相同纸型的不同变体可能有不同留白，B5 等纸型的尺寸也因驱动而异。
    private static func paperMetrics(printer: PMPrinter, names: inout [String: String]) -> [String: PrintPaperMetrics] {
        var list: Unmanaged<CFArray>?
        guard PMPrinterGetPaperList(printer, &list) == noErr,
              let papers = list?.takeUnretainedValue() else { return [:] }

        var result: [String: PrintPaperMetrics] = [:]
        for index in 0..<CFArrayGetCount(papers) {
            guard let paper = OpaquePointer(CFArrayGetValueAtIndex(papers, index)) else { continue }
            var name: Unmanaged<CFString>?
            var width = 0.0, height = 0.0
            var margins = PMPaperMargins()
            guard PMPaperGetPPDPaperName(paper, &name) == noErr,
                  let token = name?.takeUnretainedValue() as String?,
                  PMPaperGetWidth(paper, &width) == noErr, PMPaperGetHeight(paper, &height) == noErr,
                  width.isFinite, height.isFinite, width > 0, height > 0,
                  PMPaperGetMargins(paper, &margins) == noErr else { continue }

            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let rect = CGRect(x: margins.left, y: margins.top,
                              width: width - margins.left - margins.right,
                              height: height - margins.top - margins.bottom)
            guard rect.size.width > 0, rect.size.height > 0 else { continue }
            let printable = bounds.intersection(rect)
            guard !printable.isEmpty else { continue }
            var localized: Unmanaged<CFString>?
            if PMPaperCreateLocalizedName(paper, printer, &localized) == noErr {
                names[token] = localized?.takeRetainedValue() as String?
            }
            result[token] = PrintPaperMetrics(pageSize: bounds.size, printableRect: printable)
        }
        return result
    }

    // MARK: - 监听 /etc/cups 变化

    private func startWatchingCUPS() {
        queue.async { [weak self] in
            guard let self else { return }
            self.watchLock.lock()
            let alreadyWatching = self.cupsWatchSource != nil
            self.watchLock.unlock()
            guard !alreadyWatching else { return }

            let fd = open("/etc/cups", O_EVTONLY)
            guard fd >= 0 else { return }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .extend],
                queue: self.queue
            )
            source.setEventHandler { [weak self] in
                self?.scheduleDebouncedRefresh()
            }
            source.setCancelHandler {
                close(fd)
            }
            self.watchLock.lock()
            self.cupsWatchFD = fd
            self.cupsWatchSource = source
            self.watchLock.unlock()
            source.resume()
        }
    }

    private func stopWatchingCUPS() {
        watchLock.lock()
        let pending = pendingRefresh
        let source = cupsWatchSource
        pendingRefresh = nil
        cupsWatchSource = nil
        cupsWatchFD = -1
        watchLock.unlock()
        pending?.cancel()
        source?.cancel()
    }

    private func scheduleDebouncedRefresh() {
        let work = DispatchWorkItem { [weak self] in
            self?.refresh()
        }
        watchLock.lock()
        let old = pendingRefresh
        pendingRefresh = work
        watchLock.unlock()
        old?.cancel()
        queue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }
}
