import Foundation
import CryptoKit

struct GroupArchiveResult {
    let zipURL: URL
    let zipFileName: String
    let profileHash: String
    let transferDataHash: String
    let totalUncompressedSize: Int64
    let zipSize: Int64
    let topLevelFileNames: [String]
}

enum ZipArchiveError: LocalizedError {
    case emptyInput
    case fileTooLarge(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "未选择任何文件或目录"
        case .fileTooLarge(let name):
            return "文件超出 32 位 ZIP 单文件上限（4GB）：\(name)"
        case .ioFailed(let msg):
            return "ZIP 打包失败：\(msg)"
        }
    }
}

/// 零第三方依赖的标准 PKWARE ZIP32 打包器与 SyncClipboard GroupProfile 哈希生成器。
/// 严格对齐原版 Jeric-X/SyncClipboard `GroupProfile.CaclHashAndSize` 与 `System.IO.Compression.ZipArchive`。
enum ZipArchiveHelper {

    /// 安全净化文件名，移除路径穿越（`..`、`/`、`\`）与控制字符
    static func sanitizedFileName(_ raw: String, fallback: String = "received_file") -> String {
        let leaf = raw
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .last
            .map(String.init) ?? ""

        let cleanedScalars = leaf.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) &&
            scalar != "/" &&
            scalar != "\\" &&
            scalar != "\0"
        }
        var cleaned = String(String.UnicodeScalarView(cleanedScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        while cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "..", with: "_")
        }
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return fallback
        }
        return cleaned
    }

    private struct CollectedEntry {
        let entryName: String      // 使用 '/' 分隔，目录以 '/' 结尾
        let utf8NameBytes: [UInt8]
        let isDirectory: Bool
        let sourceURL: URL?
        let fileSize: Int64
        let contentHashUpper: String
    }

    private struct CentralRecord {
        let nameData: Data
        let crc32: UInt32
        let size32: UInt32
        let localHeaderOffset: UInt32
        let externalAttrs: UInt32
        let modTime: UInt16
        let modDate: UInt16
    }

    /// 打包多个文件/目录并严格按原版 SyncClipboard `GroupProfile` 算法计算组合哈希
    static func buildGroupArchive(from sourceURLs: [URL], outputDirectory: URL) throws -> GroupArchiveResult {
        guard !sourceURLs.isEmpty else {
            throw ZipArchiveError.emptyInput
        }

        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        var entries: [CollectedEntry] = []
        var seenNames = Set<String>()
        var topNames: [String] = []
        var totalSize: Int64 = 0

        for src in sourceURLs {
            let stdURL = src.standardizedFileURL
            var isDirObj: ObjCBool = false
            guard fm.fileExists(atPath: stdURL.path, isDirectory: &isDirObj) else {
                continue
            }

            let rootParent = stdURL.deletingLastPathComponent()
            let baseName = sanitizedFileName(stdURL.lastPathComponent, fallback: "item")
            if !topNames.contains(baseName) {
                topNames.append(baseName)
            }

            if isDirObj.boolValue {
                let dirEntryName = baseName + "/"
                if seenNames.insert(dirEntryName).inserted {
                    entries.append(CollectedEntry(
                        entryName: dirEntryName,
                        utf8NameBytes: Array(dirEntryName.utf8),
                        isDirectory: true,
                        sourceURL: stdURL,
                        fileSize: 0,
                        contentHashUpper: ""
                    ))
                }

                if let enumerator = fm.enumerator(
                    at: stdURL,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                    options: [],
                    errorHandler: nil
                ) {
                    while let child = enumerator.nextObject() as? URL {
                        let childStd = child.standardizedFileURL
                        var childIsDir: ObjCBool = false
                        guard fm.fileExists(atPath: childStd.path, isDirectory: &childIsDir) else { continue }

                        let relPath = relativeEntryPath(fromParent: rootParent, target: childStd, isDirectory: childIsDir.boolValue)
                        guard !relPath.isEmpty, seenNames.insert(relPath).inserted else { continue }

                        if childIsDir.boolValue {
                            entries.append(CollectedEntry(
                                entryName: relPath,
                                utf8NameBytes: Array(relPath.utf8),
                                isDirectory: true,
                                sourceURL: childStd,
                                fileSize: 0,
                                contentHashUpper: ""
                            ))
                        } else {
                            let fileSize = fileByteSize(at: childStd)
                            if fileSize > Int64(UInt32.max) {
                                throw ZipArchiveError.fileTooLarge(childStd.lastPathComponent)
                            }
                            let hash = try CryptoHelper.sha256UpperHex(fileURL: childStd)
                            totalSize += fileSize
                            entries.append(CollectedEntry(
                                entryName: relPath,
                                utf8NameBytes: Array(relPath.utf8),
                                isDirectory: false,
                                sourceURL: childStd,
                                fileSize: fileSize,
                                contentHashUpper: hash
                            ))
                        }
                    }
                }
            } else {
                // 处理同名顶层文件碰撞：若用户从不同文件夹选择了重名文件，自动附加序号避让
                var finalName = baseName
                var suffixIdx = 1
                while seenNames.contains(finalName) {
                    let ext = (baseName as NSString).pathExtension
                    let stem = (baseName as NSString).deletingPathExtension
                    finalName = ext.isEmpty ? "\(stem)_\(suffixIdx)" : "\(stem)_\(suffixIdx).\(ext)"
                    suffixIdx += 1
                }
                seenNames.insert(finalName)

                let fileSize = fileByteSize(at: stdURL)
                if fileSize > Int64(UInt32.max) {
                    throw ZipArchiveError.fileTooLarge(stdURL.lastPathComponent)
                }
                let hash = try CryptoHelper.sha256UpperHex(fileURL: stdURL)
                totalSize += fileSize
                entries.append(CollectedEntry(
                    entryName: finalName,
                    utf8NameBytes: Array(finalName.utf8),
                    isDirectory: false,
                    sourceURL: stdURL,
                    fileSize: fileSize,
                    contentHashUpper: hash
                ))
            }
        }

        guard !entries.isEmpty else {
            throw ZipArchiveError.emptyInput
        }

        // 严格对齐原版 ByteArrayComparer：按 EntryName 的 UTF-8 字节数组无符号字典序升序排列
        entries.sort { lhs, rhs in
            lhs.utf8NameBytes.lexicographicallyPrecedes(rhs.utf8NameBytes)
        }

        // 严格对齐原版 GroupProfile.CalculateEntriesHashAsync：
        // 目录："{entryName}"；文件："{entryName}|{length}|{sha256(content)}"
        var profileHasher = SHA256()
        for entry in entries {
            let line: String
            if entry.isDirectory {
                line = entry.entryName
            } else {
                line = "\(entry.entryName)|\(entry.fileSize)|\(entry.contentHashUpper)"
            }
            profileHasher.update(data: Data(line.utf8))
        }
        let profileHash = profileHasher.finalize().map { String(format: "%02X", $0) }.joined()

        // 生成标准 ZIP 文件名：File_yyyy-MM-dd_HH-mm-ss.zip
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let zipFileName = "File_\(df.string(from: Date())).zip"
        let zipURL = outputDirectory.appendingPathComponent(zipFileName)
        if fm.fileExists(atPath: zipURL.path) {
            try? fm.removeItem(at: zipURL)
        }

        try writeStoreZipArchive(entries: entries, to: zipURL)

        let transferDataHash = try CryptoHelper.sha256UpperHex(fileURL: zipURL)
        let zipSize = fileByteSize(at: zipURL)

        return GroupArchiveResult(
            zipURL: zipURL,
            zipFileName: zipFileName,
            profileHash: profileHash,
            transferDataHash: transferDataHash,
            totalUncompressedSize: totalSize,
            zipSize: zipSize,
            topLevelFileNames: topNames
        )
    }

    private static func relativeEntryPath(fromParent parent: URL, target: URL, isDirectory: Bool) -> String {
        let parentPath = parent.standardizedFileURL.path
        let targetPath = target.standardizedFileURL.path
        var rel: String
        if targetPath.hasPrefix(parentPath + "/") {
            rel = String(targetPath.dropFirst(parentPath.count + 1))
        } else {
            rel = target.lastPathComponent
        }
        rel = rel.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rel.isEmpty else { return "" }
        return isDirectory ? (rel + "/") : rel
    }

    private static func fileByteSize(at url: URL) -> Int64 {
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey])
        if let sz = vals?.fileSize {
            return Int64(sz)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 写入标准 Store (Method 0) + UTF-8 Flag (0x0800) PKWARE ZIP32 文件，流式读写避免大文件 OOM 与 NSException 崩溃
    private static func writeStoreZipArchive(entries: [CollectedEntry], to zipURL: URL) throws {
        guard entries.count <= Int(UInt16.max) else {
            throw ZipArchiveError.ioFailed("条目数量超出 ZIP32 上限（65535）")
        }

        guard FileManager.default.createFile(atPath: zipURL.path, contents: nil) else {
            throw ZipArchiveError.ioFailed("无法创建归档文件 \(zipURL.lastPathComponent)")
        }
        let outHandle = try FileHandle(forWritingTo: zipURL)
        defer { try? outHandle.close() }

        var centralRecords: [CentralRecord] = []
        let (dosTime, dosDate) = dosDateTime(for: Date())
        let utf8Flag: UInt16 = 0x0800 // Bit 11: Language encoding flag (UTF-8)

        for entry in entries {
            let offset64 = try outHandle.offset()
            if offset64 > UInt64(UInt32.max) {
                throw ZipArchiveError.fileTooLarge("归档总大小超过 4GB")
            }
            let localHeaderOffset = UInt32(offset64)
            let nameData = Data(entry.utf8NameBytes)
            guard nameData.count <= Int(UInt16.max) else {
                throw ZipArchiveError.ioFailed("归档内路径名过长：\(entry.entryName)")
            }
            let nameLen = UInt16(nameData.count)

            var crc: UInt32 = 0
            var writtenBytes: UInt64 = 0
            let initialSize32 = UInt32(entry.fileSize)

            // 预写 30 字节 Local File Header（若为文件则写完数据后回填 CRC32 与实际写入字节数）
            var localHeader = Data(capacity: 30 + nameData.count)
            localHeader.appendLE(UInt32(0x04034B50)) // Local file header signature
            localHeader.appendLE(UInt16(20))         // Version needed to extract (2.0)
            localHeader.appendLE(utf8Flag)           // General purpose bit flag (UTF-8)
            localHeader.appendLE(UInt16(0))          // Compression method: 0 (Store)
            localHeader.appendLE(dosTime)            // Last mod file time
            localHeader.appendLE(dosDate)            // Last mod file date
            localHeader.appendLE(UInt32(0))          // CRC-32 placeholder (offset +14)
            localHeader.appendLE(initialSize32)      // Compressed size (offset +18)
            localHeader.appendLE(initialSize32)      // Uncompressed size (offset +22)
            localHeader.appendLE(nameLen)            // File name length
            localHeader.appendLE(UInt16(0))          // Extra field length
            localHeader.append(nameData)

            try outHandle.write(contentsOf: localHeader)

            if !entry.isDirectory, let srcURL = entry.sourceURL {
                let inHandle = try FileHandle(forReadingFrom: srcURL)
                defer { try? inHandle.close() }

                let chunkSize = 256 * 1024
                while true {
                    let chunk: Data? = try autoreleasepool {
                        guard let data = try inHandle.read(upToCount: chunkSize), !data.isEmpty else {
                            return nil
                        }
                        return data
                    }
                    guard let data = chunk else { break }
                    writtenBytes += UInt64(data.count)
                    if writtenBytes > UInt64(UInt32.max) {
                        throw ZipArchiveError.fileTooLarge(srcURL.lastPathComponent)
                    }
                    crc = crc32Update(crc: crc, data: data)
                    try outHandle.write(contentsOf: data)
                }

                let actualSize32 = UInt32(writtenBytes)
                // 回填 Local File Header 中的 CRC-32 与实际压缩/未压缩长度（位于 localHeaderOffset + 14）
                let endOffset = try outHandle.offset()
                try outHandle.seek(toOffset: UInt64(localHeaderOffset) + 14)
                var patchBytes = Data(capacity: 12)
                patchBytes.appendLE(crc)
                patchBytes.appendLE(actualSize32)
                patchBytes.appendLE(actualSize32)
                try outHandle.write(contentsOf: patchBytes)
                try outHandle.seek(toOffset: endOffset)
            }

            let finalSize32 = entry.isDirectory ? 0 : UInt32(writtenBytes)
            let externalAttrs: UInt32 = entry.isDirectory ? 0x10 : 0x20
            centralRecords.append(CentralRecord(
                nameData: nameData,
                crc32: crc,
                size32: finalSize32,
                localHeaderOffset: localHeaderOffset,
                externalAttrs: externalAttrs,
                modTime: dosTime,
                modDate: dosDate
            ))
        }

        let cdOffset64 = try outHandle.offset()
        if cdOffset64 > UInt64(UInt32.max) {
            throw ZipArchiveError.fileTooLarge("Central Directory 偏移超过 4GB")
        }
        let cdOffset = UInt32(cdOffset64)

        var cdData = Data()
        for rec in centralRecords {
            cdData.appendLE(UInt32(0x02014B50))           // Central file header signature
            cdData.appendLE(UInt16(0x0314))               // Version made by (Unix 2.0)
            cdData.appendLE(UInt16(20))                   // Version needed to extract (2.0)
            cdData.appendLE(utf8Flag)                     // General purpose bit flag (UTF-8)
            cdData.appendLE(UInt16(0))                    // Compression method: Store
            cdData.appendLE(rec.modTime)
            cdData.appendLE(rec.modDate)
            cdData.appendLE(rec.crc32)
            cdData.appendLE(rec.size32)                   // Compressed size
            cdData.appendLE(rec.size32)                   // Uncompressed size
            cdData.appendLE(UInt16(rec.nameData.count))   // File name length
            cdData.appendLE(UInt16(0))                    // Extra field length
            cdData.appendLE(UInt16(0))                    // File comment length
            cdData.appendLE(UInt16(0))                    // Disk number start
            cdData.appendLE(UInt16(0))                    // Internal file attributes
            cdData.appendLE(rec.externalAttrs)            // External file attributes
            cdData.appendLE(rec.localHeaderOffset)        // Relative offset of local header
            cdData.append(rec.nameData)
        }
        try outHandle.write(contentsOf: cdData)

        let cdSize = UInt32(cdData.count)
        let entryCount = UInt16(centralRecords.count)

        var eocd = Data(capacity: 22)
        eocd.appendLE(UInt32(0x06054B50)) // End of central dir signature
        eocd.appendLE(UInt16(0))          // Number of this disk
        eocd.appendLE(UInt16(0))          // Disk where central directory starts
        eocd.appendLE(entryCount)         // Entries on this disk
        eocd.appendLE(entryCount)         // Total entries
        eocd.appendLE(cdSize)             // Size of central directory
        eocd.appendLE(cdOffset)           // Offset of start of central directory
        eocd.appendLE(UInt16(0))          // ZIP file comment length
        try outHandle.write(contentsOf: eocd)
    }

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func crc32Update(crc: UInt32, data: Data) -> UInt32 {
        var c = crc ^ 0xFFFFFFFF
        for byte in data {
            let idx = Int((c ^ UInt32(byte)) & 0xFF)
            c = crc32Table[idx] ^ (c >> 8)
        }
        return c ^ 0xFFFFFFFF
    }

    private static func dosDateTime(for date: Date) -> (UInt16, UInt16) {
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, comps.year ?? 2026) - 1980
        let month = max(1, min(12, comps.month ?? 1))
        let day = max(1, min(31, comps.day ?? 1))
        let hour = max(0, min(23, comps.hour ?? 0))
        let minute = max(0, min(59, comps.minute ?? 0))
        let second = max(0, min(59, comps.second ?? 0)) / 2

        let dosTime = UInt16((hour << 11) | (minute << 5) | second)
        let dosDate = UInt16((year << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
