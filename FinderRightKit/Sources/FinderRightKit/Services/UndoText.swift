import Foundation

/// 撤销相关的菜单标题与提示文案。中文即本地化 key；localize 由调用方传入
/// （主 App 传 NSLocalizedString，扩展传它按界面语言取词的 L）。
public enum UndoText {

    /// 操作本身的描述，如「移动到“Projects”（3 项）」
    public static func actionDescription(kind: UndoRecord.Kind, count: Int, name: String,
                                         localize: (String) -> String) -> String {
        switch kind {
        case .move:       return String(format: localize("移动到“%@”（%d 项）"), name, count)
        case .copy:       return String(format: localize("复制到“%@”（%d 项）"), name, count)
        case .paste:      return String(format: localize("粘贴到“%@”（%d 项）"), name, count)
        case .cut:        return String(format: localize("剪切（%d 项）"), count)
        case .createFile: return String(format: localize("新建“%@”"), name)
        case .compress:   return String(format: localize("压缩“%@”"), name)
        case .decompress: return String(format: localize("解压“%@”"), name)
        case .symlink:    return String(format: localize("创建符号链接（%d 项）"), count)
        case .convertImage: return count == 1 ? String(format: localize("转换“%@”"), name) : String(format: localize("转换图片（%d 项）"), count)
        case .rename:       return String(format: localize("批量重命名（%d 项）"), count)
        case .scaleImage:   return count == 1 ? String(format: localize("图片处理“%@”"), name) : String(format: localize("图片处理（%d 项）"), count)
        }
    }

    public static func menuTitle(for state: UndoMenuState, localize: (String) -> String) -> String {
        String(format: localize("撤销%@"),
               actionDescription(kind: state.kind, count: state.count, name: state.name, localize: localize))
    }

    /// 撤销后的提示：全部成功、部分跳过、一项未撤销三种。
    /// 多项跳过时优先展示严重异常（回滚失败遗留临时文件 > 占用改名恢复 > 普通跳过），避免严重异常被普通失败掩盖。
    public static func feedback(for record: UndoRecord, outcome: UndoOutcome, localize: (String) -> String) -> String {
        let action = actionDescription(kind: record.kind, count: record.count, name: record.name, localize: localize)
        let ordered = prioritizedSkips(outcome.skipped)
        guard let first = ordered.first else {
            return String(format: localize("已撤销：%@"), action)
        }
        var reason = skipReason(first, localize: localize)
        if ordered.count > 1 {
            let extraRollbackFailures = ordered.dropFirst().filter {
                if case .rollbackFailed = $0.reason { return true }
                return false
            }.count
            if extraRollbackFailures > 0 {
                reason += String(format: localize("等 %d 项（另有 %d 项恢复失败，请查看操作历史）"),
                                 ordered.count - 1, extraRollbackFailures)
            } else {
                reason += String(format: localize("等 %d 项"), ordered.count - 1)
            }
        }
        if outcome.undone.isEmpty {
            return String(format: localize("无法撤销：%@"), reason)
        }
        return String(format: localize("已撤销 %d 项，跳过 %d 项：%@"), outcome.undone.count, outcome.skipped.count, reason)
    }

    /// 供操作历史记录的完整失败详情：首行为摘要，多项跳过时逐行保留全部跳过项（严重异常排在最前，不丢失任何临时文件路径）。
    public static func failureDetails(for record: UndoRecord, outcome: UndoOutcome, localize: (String) -> String) -> String? {
        guard !outcome.skipped.isEmpty else { return nil }
        let summary = feedback(for: record, outcome: outcome, localize: localize)
        guard outcome.skipped.count > 1 else { return summary }
        let lines = prioritizedSkips(outcome.skipped).map { skipReason($0, localize: localize) }
        return ([summary] + lines).joined(separator: "\n")
    }

    public static func skipReason(_ skip: UndoOutcome.Skip, localize: (String) -> String) -> String {
        switch skip.reason {
        case .missing:               return String(format: localize("“%@”已不存在"), skip.name)
        case .modified:              return String(format: localize("“%@”在操作后被修改"), skip.name)
        case .originalOccupied:      return String(format: localize("“%@”原位置已有同名项目"), skip.name)
        case .originalFolderMissing: return String(format: localize("“%@”的原文件夹已不存在"), skip.name)
        case .failed(let message):   return String(format: localize("“%@”：%@"), skip.name, message)
        case .restoredToAlternate(let cause, let restoredURL):
            let detail = ExclusiveRename.rollbackFailureDescription(
                cause: cause, rollback: .relocated(restoredURL), localize: localize
            )
            return String(format: localize("“%@”：%@"), skip.name, detail)
        case .rollbackFailed(let cause, let rollbackError, let tempURL):
            let detail = ExclusiveRename.rollbackFailureDescription(
                cause: cause, rollback: .failed(tempURL: tempURL, errorMessage: rollbackError), localize: localize
            )
            return String(format: localize("“%@”：%@"), skip.name, detail)
        }
    }

    /// 按严重程度降序稳定排序跳过项，确保回滚失败与异地恢复始终排在普通跳过之前。
    private static func prioritizedSkips(_ skipped: [UndoOutcome.Skip]) -> [UndoOutcome.Skip] {
        skipped.enumerated().sorted { lhs, rhs in
            if lhs.element.reason.severity != rhs.element.reason.severity {
                return lhs.element.reason.severity > rhs.element.reason.severity
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }
}
