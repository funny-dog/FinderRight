import AppKit
import Carbon
import FinderRightKit

/// 仅向访达发一次只读查询。Finder.sdef 中的 Finder windows 同时包含后台标签页。
enum FinderWindowReader {
    private typealias Descriptor = NSAppleEventDescriptor

    enum Access { case granted, request, settings, unavailable }

    struct Snapshot: Equatable {
        let folders: [URL]
        let access: Access
    }

    /// 检查权限不会弹窗。未授权、查询超时或无结果时，保留辅助功能能读取的窗口。
    static func snapshot(fallback: () -> [URL]) -> Snapshot {
        let access: Access
        switch permission() {
        case noErr:
            if let documents = documents() {
                let folders = FileDialogNavigation.folders(documents: documents)
                if !folders.isEmpty { return Snapshot(folders: folders, access: .granted) }
            }
            access = .unavailable
        case OSStatus(errAEEventWouldRequireUserConsent): access = .request
        case OSStatus(errAEEventNotPermitted): access = .settings
        default: access = .unavailable
        }
        return Snapshot(folders: fallback(), access: access)
    }

    static func permission(request: Bool = false) -> OSStatus {
        let target = Descriptor(bundleIdentifier: "com.apple.finder")
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, kAECoreSuite, kAEGetData, request)
    }

    /// 等价于 get URL of target of every Finder window。失败与没有窗口分开处理。
    private static func documents() -> [String]? {
        func specifier(_ type: OSType, _ form: Int, _ key: Descriptor, in container: Descriptor) -> Descriptor? {
            let record = Descriptor.record()
            record.setDescriptor(Descriptor(typeCode: type), forKeyword: AEKeyword(keyAEDesiredClass))
            record.setDescriptor(Descriptor(enumCode: OSType(form)), forKeyword: AEKeyword(keyAEKeyForm))
            record.setDescriptor(key, forKeyword: AEKeyword(keyAEKeyData))
            record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
            return record.coerce(toDescriptorType: typeObjectSpecifier)
        }
        var all = OSType(kAEAll)
        guard let ordinal = Descriptor(descriptorType: typeAbsoluteOrdinal, bytes: &all, length: MemoryLayout<OSType>.size),
              let windows = specifier(0x62726F77, formAbsolutePosition, ordinal, in: Descriptor.null()), // brow
              let targets = specifier(cProperty, formPropertyID, Descriptor(typeCode: 0x66767467), in: windows), // fvtg
              let urls = specifier(cProperty, formPropertyID, Descriptor(typeCode: 0x7055524C), in: targets) // pURL
        else { return nil }

        let event = Descriptor(eventClass: kAECoreSuite, eventID: kAEGetData,
                               targetDescriptor: Descriptor(bundleIdentifier: "com.apple.finder"),
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(urls, forKeyword: keyDirectObject)
        guard let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1),
              let list = reply.paramDescriptor(forKeyword: keyDirectObject), list.descriptorType == typeAEList else { return nil }
        return (0..<list.numberOfItems).compactMap { list.atIndex($0 + 1)?.stringValue }
    }
}
