import CoreFoundation
import Foundation

// MARK: - 零字典中文拼音与首字母匹配

public enum PinyinMatchKind: Int, Comparable {
    case boundary = 1        // 非开头汉字片段命中（如 2026周报 搜 zb）
    case prefixInitials = 2  // 开头首字母/混合前缀（如 周报2026 搜 zb）
    case prefixFull = 3      // 开头全拼前缀（如 周报2026 搜 zhou）
    case initialsExact = 4   // 完整主名首字母/混合匹配（如 周报.docx 搜 zb、微信 搜 wx）
    case fullExact = 5       // 完整主名全拼匹配（如 周报.docx 搜 zhoubao、微信 搜 weixin）

    public static func < (lhs: PinyinMatchKind, rhs: PinyinMatchKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct PinyinMatchResult: Equatable {
    public let kind: PinyinMatchKind
    public let range: Range<String.Index>

    public init(kind: PinyinMatchKind, range: Range<String.Index>) {
        self.kind = kind
        self.range = range
    }
}

/// 基于 macOS 原生 `CFStringTransform` 的轻量零字典拼音匹配器。
/// - 仅在首次遇到某汉字时转写并写入进程内单字缓存；
/// - 并发查询开始前获取一次只读快照 `[UInt32: [String]]`，4 核扫描全程无锁查表；
/// - 内置精简高频多音字及 `ü→v` 别名，避免体积膨胀且保证常用词准确。
public enum PinyinMatcher {

    // MARK: - 汉字识别与查询词校验

    @inline(__always)
    public static func isHanScalar(_ value: UInt32) -> Bool {
        (value >= 0x4E00 && value <= 0x9FFF)
            || (value >= 0x3400 && value <= 0x4DBF)
            || (value >= 0xF900 && value <= 0xFAFF)
    }

    public static func containsHan(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if isHanScalar(scalar.value) { return true }
        }
        return false
    }

    /// 仅对长度 >= 2、纯 ASCII 字母数字且至少含 1 个英文字母的查询词启用拼音匹配。
    public static func isEligibleToken(_ token: String) -> Bool {
        let utf8 = token.utf8
        guard utf8.count >= 2 else { return false }
        var hasLetter = false
        for b in utf8 {
            if (b >= 65 && b <= 90) || (b >= 97 && b <= 122) {
                hasLetter = true
            } else if b >= 48 && b <= 57 {
                continue
            } else {
                return false
            }
        }
        return hasLetter
    }

    // MARK: - 线程安全单字缓存与只读快照

    private static let lock = NSLock()
    private static var cache: [UInt32: [String]] = buildInitialTable()

    private static func buildInitialTable() -> [UInt32: [String]] {
        let entries: [(String, [String])] = [
            // 常用多音字（仅列真正读音不同的常用音节，均为无声调小写）
            ("重", ["zhong", "chong"]), ("行", ["xing", "hang"]), ("长", ["chang", "zhang"]),
            ("乐", ["le", "yue"]), ("调", ["diao", "tiao"]), ("传", ["chuan", "zhuan"]),
            ("藏", ["cang", "zang"]), ("差", ["cha", "chai"]), ("还", ["hai", "huan"]),
            ("解", ["jie", "xie"]), ("校", ["xiao", "jiao"]), ("角", ["jiao", "jue"]),
            ("率", ["lv", "lu", "shuai"]), ("卡", ["ka", "qia"]), ("模", ["mo", "mu"]),
            ("参", ["can", "shen"]), ("单", ["dan", "shan"]), ("查", ["cha", "zha"]),
            ("朝", ["chao", "zhao"]), ("称", ["cheng", "chen"]), ("度", ["du", "duo"]),
            ("合", ["he", "ge"]), ("会", ["hui", "kuai"]), ("降", ["jiang", "xiang"]),
            ("露", ["lu", "lou"]), ("落", ["luo", "lao"]), ("秘", ["mi", "bi"]),
            ("奇", ["qi", "ji"]), ("强", ["qiang", "jiang"]), ("区", ["qu", "ou"]),
            ("圈", ["quan", "juan"]), ("省", ["sheng", "xing"]), ("盛", ["sheng", "cheng"]),
            ("识", ["shi", "zhi"]), ("说", ["shuo", "shui"]), ("宿", ["su", "xiu"]),
            ("提", ["ti", "di"]), ("弹", ["tan", "dan"]), ("系", ["xi", "ji"]),
            ("削", ["xue", "xiao"]), ("血", ["xue", "xie"]), ("着", ["zhe", "zhao", "zhuo"]),
            ("厦", ["sha", "xia"]), ("都", ["dou", "du"]), ("便", ["bian", "pian"]),
            ("柏", ["bai", "bo"]), ("薄", ["bao", "bo"]), ("曾", ["ceng", "zeng"]),
            ("给", ["gei", "ji"]), ("和", ["he", "huo"]), ("觉", ["jue", "jiao"]),
            ("埋", ["mai", "man"]), ("没", ["mei", "mo"]), ("屏", ["ping", "bing"]),
            ("塞", ["sai", "se"]), ("色", ["se", "shai"]), ("什", ["shen", "shi"]),
            ("似", ["si", "shi"]), ("纤", ["xian", "qian"]), ("巷", ["xiang", "hang"]),
            ("折", ["zhe", "she"]), ("粘", ["zhan", "nian"]), ("扎", ["zha", "za"]),
            ("爪", ["zhua", "zhao"]), ("数", ["shu", "shuo"]), ("得", ["de", "dei"]),
            // 常见 ü 音字补齐键盘常用的 v 别名
            ("绿", ["lv", "lu"]), ("旅", ["lv", "lu"]), ("律", ["lv", "lu"]),
            ("虑", ["lv", "lu"]), ("滤", ["lv", "lu"]), ("履", ["lv", "lu"]),
            ("铝", ["lv", "lu"]), ("缕", ["lv", "lu"]), ("氯", ["lv", "lu"]),
            ("女", ["nv", "nu"]), ("略", ["lve", "lue"]), ("掠", ["lve", "lue"]),
            ("虐", ["nve", "nue"]),
        ]
        var table: [UInt32: [String]] = [:]
        table.reserveCapacity(entries.count + 256)
        for (ch, syllables) in entries {
            guard let scalar = ch.unicodeScalars.first else { continue }
            var unique: [String] = []
            for s in syllables where !s.isEmpty && !unique.contains(s) {
                unique.append(s)
            }
            if !unique.isEmpty {
                table[scalar.value] = unique
            }
        }
        return table
    }

    /// 获取当前缓存的只读快照，供并行扫描无锁读取。
    public static func sharedSnapshot() -> [UInt32: [String]] {
        lock.lock()
        defer { lock.unlock() }
        return cache
    }

    /// 查询单个汉字的无声调小写拼音音节（命中缓存则 O(1) 返回，否则经 `CFStringTransform` 转写后缓存）。
    public static func syllables(for scalar: UInt32) -> [String] {
        guard isHanScalar(scalar) else { return [] }
        lock.lock()
        if let hit = cache[scalar] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        let transformed = transformScalarToASCIIPinyin(scalar)
        let result = transformed.isEmpty ? [] : [transformed]

        lock.lock()
        if let existing = cache[scalar] {
            lock.unlock()
            return existing
        }
        cache[scalar] = result
        lock.unlock()
        return result
    }

    private static func transformScalarToASCIIPinyin(_ scalar: UInt32) -> String {
        guard let us = UnicodeScalar(scalar) else { return "" }
        let mutable = NSMutableString(string: String(us))
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
        var ascii = ""
        ascii.reserveCapacity(mutable.length)
        for b in (mutable as String).lowercased().utf8 {
            if b >= 97 && b <= 122 {
                ascii.append(Character(UnicodeScalar(b)))
            }
        }
        return ascii
    }

    // MARK: - 拼音 / 首字母 / 混合匹配

    private struct TextUnit {
        let start: String.Index
        let end: String.Index
        let isHan: Bool
        let isASCIIAlnum: Bool
        let lowerASCII: UInt8
        let syllablesBytes: [[UInt8]]
    }

    /// 在 `text` 中匹配全拼、首字母缩写或混拼查询词 `rawToken`，返回最佳匹配档位及原文区间。
    public static func match(
        text: String,
        token rawToken: String,
        snapshot: [UInt32: [String]]? = nil
    ) -> PinyinMatchResult? {
        guard isEligibleToken(rawToken), containsHan(text) else { return nil }

        var queryBytes: [UInt8] = []
        queryBytes.reserveCapacity(rawToken.utf8.count)
        for b in rawToken.utf8 {
            queryBytes.append((b >= 65 && b <= 90) ? (b | 0x20) : b)
        }
        let qLen = queryBytes.count

        var units: [TextUnit] = []
        units.reserveCapacity(text.count)
        var idx = text.startIndex
        var lastDotUnitIndex: Int?
        var nonEmptyCount = 0
        while idx < text.endIndex {
            let next = text.index(after: idx)
            let ch = text[idx]
            if ch == "." && nonEmptyCount > 0 {
                lastDotUnitIndex = nonEmptyCount
            }
            if let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1, isHanScalar(scalar.value) {
                let syls: [String]
                if let hit = snapshot?[scalar.value] {
                    syls = hit
                } else {
                    syls = syllables(for: scalar.value)
                }
                let sylBytes = syls.map { Array($0.utf8) }
                units.append(TextUnit(
                    start: idx,
                    end: next,
                    isHan: true,
                    isASCIIAlnum: false,
                    lowerASCII: 0,
                    syllablesBytes: sylBytes
                ))
            } else if let ascii = ch.asciiValue {
                let lower = (ascii >= 65 && ascii <= 90) ? (ascii | 0x20) : ascii
                let isAlnum = (lower >= 48 && lower <= 57) || (lower >= 97 && lower <= 122)
                units.append(TextUnit(
                    start: idx,
                    end: next,
                    isHan: false,
                    isASCIIAlnum: isAlnum,
                    lowerASCII: lower,
                    syllablesBytes: []
                ))
            } else {
                units.append(TextUnit(
                    start: idx,
                    end: next,
                    isHan: false,
                    isASCIIAlnum: false,
                    lowerASCII: 0,
                    syllablesBytes: []
                ))
            }
            nonEmptyCount += 1
            idx = next
        }

        guard !units.isEmpty else { return nil }
        let stemEnd = lastDotUnitIndex ?? units.count
        var best: (kind: PinyinMatchKind, startUnit: Int, endUnit: Int)?

        func promote(kind: PinyinMatchKind, startUnit: Int, endUnit: Int) {
            if let cur = best {
                if kind > cur.kind {
                    best = (kind, startUnit, endUnit)
                } else if kind == cur.kind {
                    if startUnit < cur.startUnit
                        || (startUnit == cur.startUnit && (endUnit - startUnit) < (cur.endUnit - cur.startUnit)) {
                        best = (kind, startUnit, endUnit)
                    }
                }
            } else {
                best = (kind, startUnit, endUnit)
            }
        }

        let uCount = units.count

        // 从单个起点做 DFS + 失败记忆，避免多音字组合退化
        func matchFrom(startUnit: Int) {
            let allowBoundaryStart: Bool = {
                if startUnit == 0 { return true }
                let unit = units[startUnit]
                if unit.isHan { return true }
                if unit.isASCIIAlnum && units[startUnit - 1].isASCIIAlnum {
                    return false
                }
                return true
            }()
            guard allowBoundaryStart else { return }

            var failed = Set<Int>()
            var bestAtStart: (kind: PinyinMatchKind, endUnit: Int)?

            func classify(endUnit: Int, usedInitialOnly: Bool, isPartialLast: Bool) -> PinyinMatchKind {
                if startUnit == 0 && endUnit == stemEnd {
                    return (!usedInitialOnly && !isPartialLast) ? .fullExact : .initialsExact
                }
                if startUnit == 0 {
                    return (!usedInitialOnly && !isPartialLast) ? .prefixFull : .prefixInitials
                }
                return .boundary
            }

            func dfs(uIdx: Int, qIdx: Int, consumedHan: Bool, usedInitialOnly: Bool, isPartialLast: Bool) -> Bool {
                if qIdx == qLen {
                    guard consumedHan else { return false }
                    let kind = classify(endUnit: uIdx, usedInitialOnly: usedInitialOnly, isPartialLast: isPartialLast)
                    if let cur = bestAtStart {
                        if kind > cur.kind || (kind == cur.kind && uIdx < cur.endUnit) {
                            bestAtStart = (kind, uIdx)
                        }
                    } else {
                        bestAtStart = (kind, uIdx)
                    }
                    return kind == .fullExact
                }
                guard uIdx < uCount else { return false }

                let stateKey = ((uIdx * (qLen + 1) + qIdx) << 3)
                    | (consumedHan ? 4 : 0)
                    | (usedInitialOnly ? 2 : 0)
                    | (isPartialLast ? 1 : 0)
                if failed.contains(stateKey) { return false }

                let unit = units[uIdx]
                let qByte = queryBytes[qIdx]

                if !unit.isHan {
                    if unit.lowerASCII != 0 && unit.lowerASCII == qByte {
                        if dfs(
                            uIdx: uIdx + 1,
                            qIdx: qIdx + 1,
                            consumedHan: consumedHan,
                            usedInitialOnly: usedInitialOnly,
                            isPartialLast: isPartialLast
                        ) {
                            return true
                        }
                    }
                    failed.insert(stateKey)
                    return false
                }

                guard !unit.syllablesBytes.isEmpty else {
                    failed.insert(stateKey)
                    return false
                }

                let remaining = qLen - qIdx
                @inline(__always)
                func matchesPrefix(_ syl: [UInt8], length: Int) -> Bool {
                    for k in 1..<length where syl[k] != queryBytes[qIdx + k] {
                        return false
                    }
                    return true
                }

                // 1. 优先尝试完整音节匹配（不增加 usedInitialOnly）
                for syl in unit.syllablesBytes {
                    let sLen = syl.count
                    guard sLen > 0, sLen <= remaining, syl[0] == qByte, matchesPrefix(syl, length: sLen) else {
                        continue
                    }
                    if dfs(
                        uIdx: uIdx + 1,
                        qIdx: qIdx + sLen,
                        consumedHan: true,
                        usedInitialOnly: usedInitialOnly,
                        isPartialLast: false
                    ) {
                        return true
                    }
                }

                // 2. 若当前已能覆盖到查询串末尾，尝试末段音节前缀匹配（如 zhoub -> 周报）
                if remaining >= 2 {
                    for syl in unit.syllablesBytes {
                        guard syl.count > remaining, syl[0] == qByte, matchesPrefix(syl, length: remaining) else {
                            continue
                        }
                        if dfs(
                            uIdx: uIdx + 1,
                            qIdx: qLen,
                            consumedHan: true,
                            usedInitialOnly: usedInitialOnly,
                            isPartialLast: true
                        ) {
                            return true
                        }
                    }
                }

                // 3. 首字母匹配（消费 1 字符，标记 usedInitialOnly）
                for syl in unit.syllablesBytes where syl.first == qByte {
                    if dfs(
                        uIdx: uIdx + 1,
                        qIdx: qIdx + 1,
                        consumedHan: true,
                        usedInitialOnly: true,
                        isPartialLast: false
                    ) {
                        return true
                    }
                    break
                }

                failed.insert(stateKey)
                return false
            }

            _ = dfs(uIdx: startUnit, qIdx: 0, consumedHan: false, usedInitialOnly: false, isPartialLast: false)
            if let hit = bestAtStart {
                promote(kind: hit.kind, startUnit: startUnit, endUnit: hit.endUnit)
            }
        }

        for startUnit in 0..<uCount {
            if let cur = best, cur.kind == .fullExact { break }
            matchFrom(startUnit: startUnit)
        }

        guard let best, best.endUnit > best.startUnit else { return nil }
        return PinyinMatchResult(kind: best.kind, range: units[best.startUnit].start..<units[best.endUnit - 1].end)
    }
}
