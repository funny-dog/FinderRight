import Foundation
import AppKit
import FinderRightKit

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "adaptive link") }

// MARK: - 适应性链接

extension FinderRightService {

    /// 为选中的本地文件或文件夹创建适应性链接，同时以 RTF、带 UTF-8 声明的 HTML 与 Markdown 写入剪贴板。
    /// 失败统一返回带本地化说明的 `IPCResponse(success: false)`，由调用入口（扩展、服务、快速搜索、快捷键拦截器）各自展示一次提示，避免重复弹窗/双 Toast。
    func copyAdaptiveLink(_ req: IPCRequest) -> IPCResponse {
        SharedConfig.shared.reload()
        guard SharedConfig.shared.isActionEnabled(MenuFeatureCatalog.copyAdaptiveLink) else {
            return IPCResponse(id: req.id, success: false, message: L("适应性链接功能已关闭，请在设置中启用"))
        }
        guard let items = req.payload["items"]?.stringArrayValue, !items.isEmpty else {
            return IPCResponse(id: req.id, success: false, message: "copyAdaptiveLink 参数缺失")
        }

        let urls = items.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
        let records: [AdaptiveLinkRecord]
        do {
            records = try AdaptiveLinkStore.shared.createOrUpdateLinks(for: urls)
        } catch AdaptiveLinkStoreError.storageCorrupted {
            return IPCResponse(id: req.id, success: false, message: L("适应性链接数据损坏，无法保存"))
        } catch {
            serviceLog("copyAdaptiveLink 失败: \(error.localizedDescription)")
            return IPCResponse(id: req.id, success: false, message: L("创建适应性链接失败"))
        }

        var linkItems: [AdaptiveLinkItem] = []
        linkItems.reserveCapacity(records.count)
        for record in records {
            guard let linkURL = AdaptiveLinkURL.url(forId: record.id) else {
                serviceLog("copyAdaptiveLink 失败: 无效的链接标识")
                return IPCResponse(id: req.id, success: false, message: L("创建适应性链接失败"))
            }
            linkItems.append(AdaptiveLinkItem(title: record.displayName, url: linkURL))
        }

        let writeToPasteboard: () -> IPCResponse = {
            let payload = AdaptiveLinkFormatter.payload(for: linkItems)
            let item = NSPasteboardItem()
            if let rtfData = payload.rtfData {
                item.setData(rtfData, forType: .rtf)
            }
            item.setData(payload.htmlData, forType: .html)
            item.setString(payload.markdown, forType: .string)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.writeObjects([item]) else {
                return IPCResponse(id: req.id, success: false, message: L("无法写入剪贴板"))
            }
            let toast = linkItems.count == 1
                ? L("已复制适应性链接")
                : String(format: L("已复制 %d 条适应性链接"), linkItems.count)
            ClipboardToast.showCopied(message: toast)
            return IPCResponse(id: req.id, success: true, message: "ok")
        }
        return Thread.isMainThread ? writeToPasteboard() : DispatchQueue.main.sync(execute: writeToPasteboard)
    }

    /// 响应外部笔记点击 `finderright://link/<id>`：解析书签并按安全策略打开目标文件或文件夹。
    static func openAdaptiveLink(id: String, openSettings: @escaping () -> Void) {
        SharedConfig.shared.reload()
        guard SharedConfig.shared.isActionEnabled(MenuFeatureCatalog.copyAdaptiveLink) else {
            ClipboardToast.show(
                message: L("适应性链接功能已关闭，请在设置中启用"),
                style: .failure,
                actionTitle: L("打开设置"),
                action: openSettings
            )
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let resolution = AdaptiveLinkStore.shared.resolveLink(id: id)
            DispatchQueue.main.async {
                switch resolution {
                case .resolved(let targetURL, _):
                    var pathsToValidate = [targetURL.path]
                    if let values = try? targetURL.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey]),
                       values.isAliasFile == true && values.isSymbolicLink != true,
                       let aliasTarget = try? URL(resolvingAliasFileAt: targetURL, options: [.withoutUI, .withoutMounting]) {
                        pathsToValidate.append(aliasTarget.path)
                    }
                    guard pathsToValidate.allSatisfy({ Self.isPathAllowed($0, role: .source) }) else {
                        NSLog("[FinderRightService] 适应性链接目标路径被安全策略拒绝: %@", LogRedaction.redactPaths(targetURL.path))
                        ClipboardToast.show(message: L("安全策略拒绝打开此位置"), style: .failure)
                        return
                    }
                    switch AdaptiveLinkOpenPolicy.action(for: targetURL) {
                    case .openDefault:
                        if !NSWorkspace.shared.open(targetURL) {
                            ClipboardToast.show(message: L("无法打开目标文件"), style: .failure)
                        }
                    case .revealInFinder:
                        NSWorkspace.shared.activateFileViewerSelecting([targetURL])
                        ClipboardToast.showCopied(message: L("已在访达中显示"))
                    }
                case .inTrash:
                    ClipboardToast.show(message: L("目标文件已移入废纸篓"), style: .failure)
                case .targetMissing:
                    ClipboardToast.show(message: L("找不到目标文件，可能已被删除或所在磁盘未挂载"), style: .failure)
                case .notFound:
                    ClipboardToast.show(message: L("未找到对应的适应性链接记录"), style: .failure)
                case .storageCorrupted:
                    ClipboardToast.show(message: L("适应性链接数据损坏，无法解析"), style: .failure)
                }
            }
        }
    }
}
