import Foundation
import SQLite3
import FinderRightKit

@main
struct PreviewDocumentChecks {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("finderright-documents-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for ext in ["yaml", "yml", "toml", "ini"] {
            let file = root.appendingPathComponent("中文.\(ext)")
            let source = "name = 中文\nenabled = true\n"
            try Data(source.utf8).write(to: file)
            precondition(PreviewDocument.supports(file))
            guard case .text(let actual, _) = try PreviewDocument.read(file) else { preconditionFailure() }
            precondition(actual == source)
        }
        for name in [".gitignore", ".env", "Dockerfile", "nginx.conf", "app.config", "setup.CFG", "my.cnf", "x.properties", "x.env",
                     "main.go", "lib.rs", "App.tsx", "style.css", "theme.scss", "query.sql", "events.jsonl", "yarn.lock",
                     "zh.srt", "en.vtt", "paper.tex", "notes.org"] {
            let file = root.appendingPathComponent(name)
            let source = "# 中文注释\nkey=value\n"
            try Data(source.utf8).write(to: file)
            precondition(PreviewDocument.supports(file) && PreviewDocument.sniffsText(file), name)
            guard case .text(let actual, _) = try PreviewDocument.read(file) else { preconditionFailure(name) }
            precondition(actual == source, name)
        }
        precondition(!PreviewDocument.sniffsText(root.appendingPathComponent("a.yaml")))
        precondition(!PreviewDocument.sniffsText(root.appendingPathComponent("a.bin")))
        let store = root.appendingPathComponent(".DS_Store")
        try Data([0, 0, 0, 1, 0x42, 0x75, 0x64, 0x31]).write(to: store)
        expectFailure { _ = try PreviewDocument.read(store) }
        let invalidUTF8 = root.appendingPathComponent("binary.conf")
        try Data([0xC3, 0x28, 0xFF]).write(to: invalidUTF8)
        expectFailure { _ = try PreviewDocument.read(invalidUTF8) }
        let markdown = root.appendingPathComponent("说明.md")
        try Data("\u{FEFF}---\r\ntitle: 中文\r\ntags: [a]\r\n---\r\n# 标题\n正文\n".utf8).write(to: markdown)
        guard case .markdown(let body, let frontMatter) = try PreviewDocument.readMarkdown(markdown) else { preconditionFailure() }
        precondition(frontMatter == "title: 中文\ntags: [a]" && body == "# 标题\n正文\n", "应拆出开头元信息并去掉 BOM，实际：\(String(describing: frontMatter)) / \(body)")
        try Data("---\n\n# 开头是分隔线\n".utf8).write(to: markdown)
        guard case .markdown(let unclosed, let none) = try PreviewDocument.readMarkdown(markdown) else { preconditionFailure() }
        precondition(none == nil && unclosed.hasPrefix("---"), "没有闭合行时 --- 是普通分隔线")
        try Data("# 不在开头\n---\na: 1\n---\n".utf8).write(to: markdown)
        guard case .markdown(_, let notFirst) = try PreviewDocument.readMarkdown(markdown) else { preconditionFailure() }
        precondition(notFirst == nil)
        precondition(!PreviewDocument.supports(markdown), "Markdown 由独立扩展处理，文件预览扩展不接")
        try Data(repeating: 65, count: 1_048_577).write(to: markdown)
        expectFailure { _ = try PreviewDocument.readMarkdown(markdown) }
        try Data([0x23, 0x20, 0, 1]).write(to: markdown)
        expectFailure { _ = try PreviewDocument.readMarkdown(markdown) }
        let text = root.appendingPathComponent("utf16.ini")
        try "中文 = 内容".data(using: .utf16)!.write(to: text)
        guard case .text(let decoded, _) = try PreviewDocument.read(text) else { preconditionFailure() }
        precondition(decoded == "中文 = 内容")
        try Data([0, 1, 2]).write(to: text)
        expectFailure { _ = try PreviewDocument.read(text) }
        try Data(repeating: 65, count: 1_048_577).write(to: text)
        guard case .text(let prefix, let truncated) = try PreviewDocument.read(text) else { preconditionFailure() }
        precondition(prefix.utf8.count == 1_048_576 && truncated)
        let notebook = root.appendingPathComponent("sample.ipynb")
        let sample: [String: Any] = ["nbformat": 4, "cells": [
            ["cell_type": "markdown", "source": ["# 标题\n", "\n**加粗**"]],
            ["cell_type": "code", "source": "print(1)", "outputs": [
                ["output_type": "stream", "text": ["1\n"]],
                ["output_type": "display_data", "data": ["text/plain": "中文输出"]],
                ["output_type": "display_data", "data": ["text/html": "<script>bad()</script>"]]
            ]]
        ]]
        try JSONSerialization.data(withJSONObject: sample).write(to: notebook)
        guard case .notebook(let cells, let truncated) = try PreviewDocument.read(notebook) else { preconditionFailure() }
        precondition(!truncated && cells.count == 2 && cells[0].source.contains("标题"))
        precondition(cells[1].outputs == ["1\n", "中文输出"] && cells[1].omittedRichOutput)
        var many = sample
        many["cells"] = Array(repeating: ["cell_type": "raw", "source": "x"], count: 201)
        try JSONSerialization.data(withJSONObject: many).write(to: notebook)
        guard case .notebook(let limited, let reachedLimit) = try PreviewDocument.read(notebook) else { preconditionFailure() }
        precondition(limited.count == 200 && reachedLimit)
        try Data("{\"nbformat\":4,\"cells\":[{\"cell_type\":\"code\"}]}".utf8).write(to: notebook)
        expectFailure { _ = try PreviewDocument.read(notebook) }
        try Data("not json".utf8).write(to: notebook)
        expectFailure { _ = try PreviewDocument.read(notebook) }

        let database = root.appendingPathComponent("sample.sqlite")
        var connection: OpaquePointer?
        precondition(sqlite3_open(database.path, &connection) == SQLITE_OK)
        let db = connection!
        defer { sqlite3_close(db) }
        func sql(_ source: String) {
            let result = sqlite3_exec(db, source, nil, nil, nil)
            precondition(result == SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        }
        sql("CREATE TABLE products (id INTEGER, name TEXT, payload BLOB, optional TEXT, doubled AS (id*2)); INSERT INTO products (id,name,payload) VALUES (1,'苹果',X'1234'); CREATE TABLE \"quote'\"\"table\" (value TEXT); CREATE VIEW ignored_view AS SELECT * FROM products;")
        let original = try Data(contentsOf: database)
        guard case .database(let tables, let databaseLimit) = try PreviewDocument.read(database) else { preconditionFailure() }
        precondition(!databaseLimit && tables.count == 2)
        let products = tables.first { $0.name == "products" }!
        precondition(products.columns.count == 4 && products.columns[1] == "name · TEXT")
        precondition(products.rows == [["1", "苹果", "BLOB (2 bytes)", "NULL"]])
        let after = try Data(contentsOf: database)
        precondition(after == original)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        precondition(names.allSatisfy { !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") })
        sql("WITH RECURSIVE n(x) AS (VALUES(2) UNION ALL SELECT x+1 FROM n WHERE x<60) INSERT INTO products(id,name) SELECT x,'测试' FROM n")
        guard case .database(let moreTables, _) = try PreviewDocument.read(database) else { preconditionFailure() }
        let moreProducts = moreTables.first { $0.name == "products" }!
        precondition(moreProducts.rows.count == 50 && moreProducts.truncated)
        let missing = root.appendingPathComponent("missing.sqlite")
        expectFailure { _ = try PreviewDocument.read(missing) }
        precondition(!FileManager.default.fileExists(atPath: missing.path))
        let broken = root.appendingPathComponent("broken.sqlite")
        try Data("not sqlite".utf8).write(to: broken)
        expectFailure { _ = try PreviewDocument.read(broken) }
        let link = root.appendingPathComponent("link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: database)
        expectFailure { _ = try PreviewDocument.read(link) }

        let csv = root.appendingPathComponent("表格.csv")
        try "名称,城市\n张三,北京\n".write(to: csv, atomically: true, encoding: .utf8)
        precondition(PreviewDocument.supports(csv))
        guard case .table(let csvTable) = try PreviewDocument.read(csv) else { preconditionFailure() }
        precondition(csvTable.columns == ["名称", "城市"] && csvTable.rows == [["张三", "北京"]])
        let tsv = root.appendingPathComponent("表格.tsv")
        try "a,b\tc\n1,2\t3\n".write(to: tsv, atomically: true, encoding: .utf8)
        precondition(PreviewDocument.supports(tsv))
        guard case .table(let tsvTable) = try PreviewDocument.read(tsv) else { preconditionFailure() }
        precondition(tsvTable.columns == ["a,b", "c"], "TSV 不按逗号分列")
        let propertyList = root.appendingPathComponent("信息.plist")
        try PropertyListSerialization.data(fromPropertyList: ["键": "值"], format: .binary, options: 0).write(to: propertyList)
        precondition(PreviewDocument.supports(propertyList))
        guard case .propertyList(let plistText, let binaryPlist, _) = try PreviewDocument.read(propertyList) else { preconditionFailure() }
        precondition(binaryPlist && plistText.contains("<key>键</key>") && plistText.contains("<string>值</string>"))

        // 单行压缩 JSON 格式化：保留键顺序、大整数、中文、斜杠、空容器，并忽略尾部单个换行
        let minifiedJSON = root.appendingPathComponent("minified.json")
        let minifiedRaw = "{\"z\":18446744073709551615,\"a\":\"中文\\\"引号\\\"\",\"url\":\"https://a.b/c\",\"empty\":{},\"list\":[],\"items\":[1,true,null]}\n"
        try Data(minifiedRaw.utf8).write(to: minifiedJSON)
        precondition(PreviewDocument.supports(minifiedJSON) && !PreviewDocument.sniffsText(minifiedJSON))
        guard case .json(let rawJSON, let formattedJSON?, let truncatedJSON) = try PreviewDocument.read(minifiedJSON) else {
            preconditionFailure("小体积单行 JSON 应生成格式化版本")
        }
        precondition(rawJSON == minifiedRaw && !truncatedJSON)
        let expectedFormatted = """
        {
          "z": 18446744073709551615,
          "a": "中文\\"引号\\"",
          "url": "https://a.b/c",
          "empty": {},
          "list": [],
          "items": [
            1,
            true,
            null
          ]
        }
        """
        precondition(formattedJSON == expectedFormatted, "格式化结果不符：\n\(formattedJSON)")

        // 已是多行 JSON、空对象、非法 JSON、超体积与深嵌套应回退原文而不报错
        let prettyJSON = root.appendingPathComponent("pretty.json")
        let prettySource = "{\n  \"a\": 1\n}\n"
        try Data(prettySource.utf8).write(to: prettyJSON)
        guard case .json(let prettyRaw, let prettyFormatted, false) = try PreviewDocument.read(prettyJSON) else { preconditionFailure() }
        precondition(prettyRaw == prettySource && prettyFormatted == nil, "多行 JSON 不应重复格式化")

        let invalidJSON = root.appendingPathComponent("broken.json")
        try Data("{not valid json}".utf8).write(to: invalidJSON)
        guard case .json(let brokenRaw, let brokenFormatted, false) = try PreviewDocument.read(invalidJSON) else { preconditionFailure() }
        precondition(brokenRaw == "{not valid json}" && brokenFormatted == nil, "非法 JSON 应保留原文而非报错")

        precondition(PreviewJSONFormatter.formatMinified("{}") == nil && PreviewJSONFormatter.formatMinified("[]") == nil)
        let oversized = "{\"a\":\"" + String(repeating: "x", count: PreviewJSONFormatter.maxFormattedInputBytes) + "\"}"
        precondition(PreviewJSONFormatter.formatMinified(oversized) == nil, "超出单行 JSON 格式化上限应回退原文")
        let deepNesting = String(repeating: "[", count: 900) + "1" + String(repeating: "]", count: 900)
        precondition(PreviewJSONFormatter.formatMinified(deepNesting, maxOutputBytes: 4096) == nil, "输出超限时应安全回退原文")

        // 无扩展名单行 JSON（嗅探文本）也支持自动格式化
        let extensionlessJSON = root.appendingPathComponent("api_response")
        try Data("{\"ok\":true,\"count\":2}".utf8).write(to: extensionlessJSON)
        guard case .json(_, let autoFormatted?, false) = try PreviewDocument.read(extensionlessJSON) else {
            preconditionFailure("无扩展名单行 JSON 应自动格式化")
        }
        precondition(autoFormatted == "{\n  \"ok\": true,\n  \"count\": 2\n}")

        print("✓ 文档预览检查通过（配置编码与上限、点文件/无扩展名/配置扩展名嗅探、单行 JSON 格式化与降级、Markdown 元信息与上限、Notebook 单元与输出、SQLite 普通表/只读/截断/损坏文件、CSV/TSV 表格与 GBK、二进制 plist 转 XML）")
    }

    private static func expectFailure(_ block: () throws -> Void) {
        do { try block(); preconditionFailure("应拒绝该输入") } catch { }
    }
}
