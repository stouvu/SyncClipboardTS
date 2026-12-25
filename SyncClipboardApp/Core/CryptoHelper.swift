import Foundation
import CryptoKit

enum CryptoHelper {
    /// 计算二进制数据的 SHA-256，返回 64 位大写十六进制字符串（严格对齐 SyncClipboard Utility.CalculateSHA256）
    static func sha256UpperHex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    /// 对 UTF-8 无 BOM 字符串计算 64 位大写 SHA-256
    static func sha256UpperHex(_ text: String) -> String {
        return sha256UpperHex(Data(text.utf8))
    }

    /// 流式计算大文件 SHA-256（分块 256KB 读取，防止内存峰值过大；使用 throwing read 避免 NSException 崩溃）
    static func sha256UpperHex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 256 * 1024
        while true {
            let chunk: Data? = try autoreleasepool {
                guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else {
                    return nil
                }
                return data
            }
            guard let data = chunk else { break }
            hasher.update(data: data)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    /// 格式化字节数为可读字符串
    static func formatByteSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: max(0, bytes))
    }

    /// 计算 SyncClipboard 的 Image / File 组合哈希：
    /// Profile.Hash = UpperHex(SHA256(UTF8_noBOM("\(fileName)|\(contentSha256Upper)")))
    static func combineFileProfileHash(fileName: String, contentHashUpper: String) -> String {
        let pureName = (fileName as NSString).lastPathComponent
        let combined = "\(pureName)|\(contentHashUpper.uppercased())"
        return sha256UpperHex(combined)
    }

    /// 忽略大小写比较两个 SHA-256 字符串是否一致
    static func sha256Equal(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let l = lhs?.trimmingCharacters(in: .whitespacesAndNewlines),
              let r = rhs?.trimmingCharacters(in: .whitespacesAndNewlines),
              l.count == 64, r.count == 64 else {
            return false
        }
        return l.caseInsensitiveCompare(r) == .orderedSame
    }

    /// 按 C# string.Length（UTF-16 码元数量）安全截取前 maxUTF16Units 个字符，避免截断 Emoji 代理对
    static func utf16SafePrefix(_ text: String, maxUTF16Units: Int) -> String {
        let utf16 = text.utf16
        guard utf16.count > maxUTF16Units else { return text }
        var endIdx = utf16.index(utf16.startIndex, offsetBy: maxUTF16Units)
        // 如果恰好落在高低代理对中间，回退 1 个 UTF-16 单元以保证合法 Unicode 标量边界
        if endIdx > utf16.startIndex,
           let scalarIdx = endIdx.samePosition(in: text) {
            return String(text[..<scalarIdx])
        } else if endIdx > utf16.startIndex {
            endIdx = utf16.index(before: endIdx)
            if let scalarIdx = endIdx.samePosition(in: text) {
                return String(text[..<scalarIdx])
            }
        }
        return String(text.prefix(maxUTF16Units))
    }
}
