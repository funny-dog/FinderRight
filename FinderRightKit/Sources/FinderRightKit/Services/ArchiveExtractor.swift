import Foundation

/// 可控的压缩包解压执行器：支持裸单文件（`.gz` / `.bz2` / `.xz`）与归档压缩包（`.zip` / `.tar*` / 加密 ZIP），
/// 支持实时取消子进程并清理 `ScratchDirectoryRegistry` 临时目录，并区分「加密包密码取消」与「解压中途取消」。
public enum ArchiveExtractor {

    public enum CancellationReason: Equatable {
        /// 加密压缩包在密码输入框中点了「取消」
        case passwordPrompt
        /// 排队中或解压进行中被用户主动取消
        case userInterrupted
    }

    public enum Stage: Equatable {
        case waitingForPassword
        case extracting(progress: FileTransferByteProgress?)
        case finalizing
    }

    public enum Outcome: Equatable {
        case extracted(URL)
        case cancelled(CancellationReason)
        case failed(String)
    }

    public struct ToolCommand {
        public let executableURL: URL
        public let arguments: [String]
        public let currentDirectoryURL: URL?
        public let standardOutput: FileHandle?

        public init(
            executableURL: URL,
            arguments: [String],
            currentDirectoryURL: URL? = nil,
            standardOutput: FileHandle? = nil
        ) {
            self.executableURL = executableURL
            self.arguments = arguments
            self.currentDirectoryURL = currentDirectoryURL
            self.standardOutput = standardOutput
        }
    }

    public static func extract(
        archiveURL url: URL,
        fileManager: FileManager = .default,
        scratchRegistry: ScratchDirectoryRegistry = ScratchDirectoryRegistry(),
        cancellationToken: ProcessCancellationToken = ProcessCancellationToken(),
        askPassword: ((String, Bool) -> String?)? = nil,
        runTool: ((ToolCommand, ProcessCancellationToken) throws -> ProcessRunner.Result)? = nil,
        onStage: ((Stage) -> Void)? = nil,
        logHandler: ((String) -> Void)? = nil,
        localize: (String) -> String = { NSLocalizedString($0, comment: "notification") }
    ) -> Outcome {
        if cancellationToken.isCancelled {
            return .cancelled(.userInterrupted)
        }

        let dir = url.deletingLastPathComponent()
        let filename = url.lastPathComponent
        let lower = filename.lowercased()
        let archive = url.path

        let isTarGz = lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz")
        let isTarBz2 = lower.hasSuffix(".tar.bz2") || lower.hasSuffix(".tbz")
        let isTarXz = lower.hasSuffix(".tar.xz") || lower.hasSuffix(".txz")
        let isBareGz = lower.hasSuffix(".gz") && !isTarGz
        let isBareBz2 = lower.hasSuffix(".bz2") && !isTarBz2
        let isBareXz = lower.hasSuffix(".xz") && !isTarXz

        let executeTool: (ToolCommand) throws -> ProcessRunner.Result = { command in
            if let runTool {
                return try runTool(command, cancellationToken)
            }
            return try ProcessRunner.run(
                executableURL: command.executableURL,
                arguments: command.arguments,
                currentDirectoryURL: command.currentDirectoryURL,
                standardOutput: command.standardOutput,
                cancellationToken: cancellationToken
            )
        }

        // 裸 .gz / .bz2 / .xz 单文件（非 tar 归档）
        if isBareGz || isBareBz2 || isBareXz {
            let rawTargetName = (filename as NSString).deletingPathExtension
            let rawURL = URL(fileURLWithPath: rawTargetName)
            let rawExt = rawURL.pathExtension

            let scratch: URL
            do {
                scratch = try scratchRegistry.makeScratchDirectory(in: dir)
            } catch {
                logHandler?("创建解压暂存目录失败: \(error.localizedDescription)")
                return .failed(localize("无法在当前目录创建文件"))
            }
            defer { scratchRegistry.remove(scratch) }

            let tempFileURL = scratch.appendingPathComponent(rawTargetName)
            fileManager.createFile(atPath: tempFileURL.path, contents: nil)
            guard let outHandle = try? FileHandle(forWritingTo: tempFileURL) else {
                logHandler?("无法创建解压暂存文件: \(tempFileURL.path)")
                return .failed(localize("无法在当前目录创建文件"))
            }

            if isBareXz {
                onStage?(.extracting(progress: nil))
                do {
                    try XZDecompressor.decompress(
                        from: url,
                        to: outHandle,
                        isCancelled: { cancellationToken.isCancelled },
                        onProgress: { progress in
                            onStage?(.extracting(progress: progress))
                        }
                    )
                    try? outHandle.close()
                } catch XZDecompressor.Failure.cancelled {
                    try? outHandle.close()
                    logHandler?("decompress .xz cancelled: \(url.path)")
                    return .cancelled(.userInterrupted)
                } catch {
                    try? outHandle.close()
                    if cancellationToken.isCancelled {
                        return .cancelled(.userInterrupted)
                    }
                    logHandler?("decompress .xz failed: \(error)")
                    return .failed(localize("文件已损坏或不是有效的 xz 格式"))
                }
            } else {
                let tool: (executable: String, arguments: [String]) = isBareGz
                    ? ("/usr/bin/gunzip", ["-kc", archive])
                    : ("/usr/bin/bunzip2", ["-kc", archive])

                onStage?(.extracting(progress: nil))
                let result: ProcessRunner.Result
                do {
                    result = try executeTool(
                        ToolCommand(
                            executableURL: URL(fileURLWithPath: tool.executable),
                            arguments: tool.arguments,
                            currentDirectoryURL: dir,
                            standardOutput: outHandle
                        )
                    )
                    try? outHandle.close()
                } catch {
                    try? outHandle.close()
                    if cancellationToken.isCancelled {
                        return .cancelled(.userInterrupted)
                    }
                    logHandler?("decompress single file error: \(error.localizedDescription)")
                    return .failed(error.localizedDescription)
                }

                if result.cancelled || cancellationToken.isCancelled {
                    logHandler?("decompress single file cancelled: \(url.path)")
                    return .cancelled(.userInterrupted)
                }
                guard result.status == 0 else {
                    logHandler?("decompress single file failed (exit \(result.status)): \(result.stderr)")
                    return .failed(toolFailureMessage(status: result.status, stderr: result.stderr, localize: localize))
                }
            }

            if cancellationToken.isCancelled {
                return .cancelled(.userInterrupted)
            }

            onStage?(.finalizing)
            do {
                let placed = try ExclusiveRename.move(tempFileURL, into: dir, fileManager: fileManager) { n in
                    ExtractedOutput.candidateName(rawTargetName, keepExtension: !rawExt.isEmpty, attempt: n)
                }
                logHandler?("decompress single file succeeded: \(placed.path)")
                return .extracted(placed)
            } catch {
                logHandler?("decompress single file finalize failed: \(error)")
                return .failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }

        // 归档压缩包（zip、tar、tar.gz、tar.bz2、tar.xz 等）
        var baseName = url.deletingPathExtension().lastPathComponent
        if isTarGz && baseName.lowercased().hasSuffix(".tar") {
            baseName = (baseName as NSString).deletingPathExtension
        } else if isTarBz2 && baseName.lowercased().hasSuffix(".tar") {
            baseName = (baseName as NSString).deletingPathExtension
        } else if isTarXz && baseName.lowercased().hasSuffix(".tar") {
            baseName = (baseName as NSString).deletingPathExtension
        }

        let scratch: URL
        do {
            scratch = try scratchRegistry.makeScratchDirectory(in: dir)
        } catch {
            logHandler?("创建解压暂存目录失败: \(error.localizedDescription)")
            return .failed(localize("无法在当前目录创建文件"))
        }
        defer { scratchRegistry.remove(scratch) }

        let output = scratch.appendingPathComponent("out", isDirectory: true)
        do {
            try fileManager.createDirectory(at: output, withIntermediateDirectories: false)
        } catch {
            logHandler?("创建解压目录失败: \(error.localizedDescription)")
            return .failed(localize("无法在当前目录创建文件"))
        }

        let isZip = url.pathExtension.lowercased() == "zip"
        if isZip, let probe = ZipProbe.inspect(url), probe.hasEncryptedEntries {
            if let failureOrCancel = extractEncryptedZip(
                url,
                into: output,
                legacyNames: probe.hasNonUTF8LegacyNames,
                cancellationToken: cancellationToken,
                askPassword: askPassword,
                onStage: onStage,
                logHandler: logHandler,
                localize: localize
            ) {
                return failureOrCancel
            }
        } else {
            let tool: (executable: String, arguments: [String]) = isZip
                ? ("/usr/bin/ditto", ["-x", "-k", archive, output.path])
                : ("/usr/bin/tar", ["-xf", archive, "-C", output.path])

            onStage?(.extracting(progress: nil))
            let result: ProcessRunner.Result
            do {
                result = try executeTool(
                    ToolCommand(
                        executableURL: URL(fileURLWithPath: tool.executable),
                        arguments: tool.arguments,
                        currentDirectoryURL: output
                    )
                )
            } catch {
                if cancellationToken.isCancelled {
                    return .cancelled(.userInterrupted)
                }
                logHandler?("decompress archive error: \(error.localizedDescription)")
                return .failed(error.localizedDescription)
            }
            if result.cancelled || cancellationToken.isCancelled {
                logHandler?("decompress archive cancelled: \(url.path)")
                return .cancelled(.userInterrupted)
            }
            guard result.status == 0 else {
                logHandler?("decompress archive failed (exit \(result.status)): \(result.stderr)")
                return .failed(toolFailureMessage(status: result.status, stderr: result.stderr, localize: localize))
            }
        }

        if cancellationToken.isCancelled {
            return .cancelled(.userInterrupted)
        }

        onStage?(.finalizing)
        do {
            let placed = try ExtractedOutput.place(extractedRoot: output, into: dir, folderName: baseName)
            logHandler?("decompress archive succeeded: \(placed.path)")
            return .extracted(placed)
        } catch {
            logHandler?("decompress archive finalize failed: \(error)")
            return .failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
    }

    /// 加密 zip：密码框 → bsdtar 解压；返回 nil 表示解压成功，否则返回失败或取消结果。
    private static func extractEncryptedZip(
        _ archive: URL,
        into output: URL,
        legacyNames: Bool,
        cancellationToken: ProcessCancellationToken,
        askPassword: ((String, Bool) -> String?)?,
        onStage: ((Stage) -> Void)?,
        logHandler: ((String) -> Void)?,
        localize: (String) -> String
    ) -> Outcome? {
        var retrying = false
        while true {
            if cancellationToken.isCancelled {
                return .cancelled(.userInterrupted)
            }
            onStage?(.waitingForPassword)
            guard let password = askPassword?(archive.lastPathComponent, retrying) else {
                let reason: CancellationReason = cancellationToken.isCancelled ? .userInterrupted : .passwordPrompt
                logHandler?("decompress encrypted zip cancelled (\(reason)): \(archive.path)")
                return .cancelled(reason)
            }
            if cancellationToken.isCancelled {
                return .cancelled(.userInterrupted)
            }
            guard !password.isEmpty else {
                retrying = true
                continue
            }

            onStage?(.extracting(progress: nil))
            let outcome: EncryptedZipExtractor.Outcome
            do {
                outcome = try EncryptedZipExtractor.extract(
                    archive,
                    into: output,
                    password: password,
                    legacyNames: legacyNames,
                    cancellationToken: cancellationToken
                )
            } catch {
                if cancellationToken.isCancelled {
                    return .cancelled(.userInterrupted)
                }
                logHandler?("decompress encrypted zip error: \(error.localizedDescription)")
                return .failed(error.localizedDescription)
            }
            switch outcome {
            case .extracted:
                return nil
            case .cancelled:
                logHandler?("decompress encrypted zip interrupted by user: \(archive.path)")
                return .cancelled(.userInterrupted)
            case .wrongPassword:
                logHandler?("decompress encrypted zip: wrong passphrase, asking again")
                retrying = true
            case .failed(let status, let stderr):
                logHandler?("decompress encrypted zip failed (exit \(status)): \(stderr)")
                return .failed(toolFailureMessage(status: status, stderr: stderr, localize: localize))
            }
        }
    }

    private static func toolFailureMessage(status: Int32, stderr: String, localize: (String) -> String) -> String {
        OperationRecord.summary(of: stderr) ?? String(format: localize("解压工具退出码 %d"), status)
    }
}
